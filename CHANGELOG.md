# Changelog

All notable changes to the **Curio** bookmark assistant will be documented in this file.

## [Phase 0] — Scaffold & Theme System (Completed)
- **Aesthetic Definition**: Integrated the heavy high-contrast **Bold Typography** design guidelines combined with a frosted **Liquid-Glass** material skin.
- **Grids & Layouts**: Placed the core container structure using `GlassScaffold` paired with top/bottom bars and a shape-morphing `LiquidGlassFab`.
- **Adaptive Sizing**: Added three dynamic performance-conscious styling levels: `Full`, `Blur`, and `Solid` to support low-RAM devices gracefully.
- **Color System**: Aligned system palettes directly with deep high-contrast Material You configurations.

## [Phase 1] — Authentication (OAuth 2.0 PKCE) (Completed)
- **PKCE Flow Generator**: Configured high-entropy cryptographic verifiers and secure S256 code challenge generation.
- **Crypto-Secured Token Store**: Integrated `AES/GCM/NoPadding` encryption using Android's `KeyStore` provider to encrypt credentials inside Preferences DataStore.
- **Deep Link Callback Routing**: Implemented singleTask custom scheme `curio-oauth://callback` routing handled cleanly inside `MainActivity`.
- **Manual Dependency Injection**: Set up `AppContainer` pattern to enable constructor injection without KSP compile delays.
- **Session Control UI**: Created a Material 3 High-Fidelity Login display with real-time feedback and dynamic session checks.

## [Phase 2] — Local Caching & Sync Orchestration (Completed)
- **Room SQLite Layer**: Set up reactive `AppDatabase`, compiled with KSP compiler, exposing high-performance `Flow<List<Bookmark>>`.
- **Remote Integration**: Configured Retrofit mapping of X v2 Bookmark lists with cursors, custom pagination, and local persistence.
- **Defensive Error Handling**: Captured X v2 core API Rate Limits (`429`), parsed Epoch Reset intervals, and mapped lockout timers directly to client-facing count-downs.

## [Phase 3] — OCR & AI Curation Engine (Completed)
- **On-Device local ML Kit OCR**: Implemented full Latin-based Google ML Kit Text Recognition inside `OcrAnalyzer`, allowing users to parse text overlays directly from screenshot image documents.
- **Smart Dual-Mode AI Analyzer**: Developed dual-mode AI processing coordinating a local keyword classifier for offline use and cloud `xAI Grok` REST endpoints (`grok-3-mini` for analysis, `grok-3` for chat) inside `XAiAnalyzer`.
- **Curation Dashboard**: Built dynamic category tag cards, auto-scroll flow chips, curation action widgets, and database purge controls inside `BookmarkApp`.

## [Phase 4] — Search & Multi-Filter Queries (Completed)
- **High-Fidelity Text Querying**: Built reactive search filters scanning both raw bookmark text, local OCR text extractions, and curated AI summary cards.
- **Dynamic Category Sliding Rail**: Integrated a custom horizontal-scroll category selection bar with color-coded active states.
- **Dismissible Filter States**: Implemented an active criteria chip banner highlighting current queries, categories, or selected tags with instant "Clear All" feedback.

## [Phase 5] — Interactive Insights & Unified Data Filtering (Completed)
- **Global Metric Hero Cards**: Built high-contrast frosted stats panels mapping total records, AI-curated bookmarks, and OCR screenshot syncs.
- **Proportional Share Bars**: Generated colorful category distribution bar-charts reflecting actual SQLite frequencies.
- **Interactive Topic Tag Cloud**: Programmed an active FlowRow of tag chips in both Insights and Bookmark cards; tapping any topic tag instantly executes a direct query filter across the feed.

## [Phase 6] — Portability, Copy, Share, & Export (Completed)
- **High-Fidelity Backup & Schema Export**: Designed full JSON backup exports, creating a secure, serialized backup array of all bookmark, OCR, and AI metadata.
- **Quick-Curation Clipboard Copies**: Programmed an elegant copy icon on every bookmark card header to format and save curated AI details to the clipboard.
- **Native Context Sharing**: Integrated system-level android share dialog handlers to dispatch curated bookmark data and backup JSON files cleanly across other applications.

## [Phase 7] — Wiring Audit, Stabilization & Robolectric Unit Testing (Completed)
- **Stable Software Cryptographic Fallback**: Added a software-backed AES-GCM encryption fallback to token secure storage (`TokenStore`) for environments where the hardware `AndroidKeyStore` provider is absent (specifically during Robolectric JVM unit and screenshot tests).
- **Quality-of-Life Test Assertions**: Integrated a robust cryptographic roundtrip test suite in `ExampleRobolectricTest` to verify secure local session persistence.

## [Branding] — Adaptive App Icon & In-App Logo (Completed)
- **X-Theme Brand Mark**: Replaced the placeholder Android-robot launcher icon with a custom Curio mark — a bookmark ribbon with a knocked-out AI "spark" — rendered in the monochrome **X aesthetic** (flat near-black field, pure-white glyph) to echo the app's X-bookmark source.
- **Adaptive Iconography**: Authored vector `ic_launcher_background`, `ic_launcher_foreground`, and a dedicated `ic_launcher_monochrome` drawable, wired through the `mipmap-anydpi-v26` adaptive-icon configs with the mark held inside the 66dp safe zone so no launcher mask clips it.
- **Material You Themed Icons**: Added the proper `<monochrome>` silhouette so Android 13+ launchers re-tint the icon to the user's wallpaper palette — the previous config incorrectly pointed `monochrome` at the full-color foreground.
- **Legacy Raster Fallbacks**: Generated lossless `ic_launcher`/`ic_launcher_round` WebP bitmaps across `mdpi…xxxhdpi` for the API 24–25 devices that predate adaptive icons (`minSdk = 24`), plus a 512px Play Store listing icon.
- **Theme-Aware Compose Logo**: Introduced `CurioLogo` / `CurioLogoMark` components redrawing the identical 108-viewport mark on a Compose `Canvas`, tinting through `MaterialTheme.colorScheme` (light/dark + dynamic color); swapped the placeholder lock glyph in the OAuth login hero for the live brand mark.
- **Reproducible Asset Pipeline**: Added `tools/gen_logo_previews.py` and `tools/gen_launcher_rasters.py` so every icon density and the store asset regenerate from a single source geometry.



## [Compliance] — Checklist Verification Fixes

Brought the build into line with the master feature checklist's critical constraints and gaps.

### Critical constraints
- **minSdk 24 → 31**: dynamic color + RenderEffect glass both require API 31.
- **Foreground-only enrichment**: removed the background cloud-AI loop from `BookmarkSweeperService` (it summarized/classified via the xAI cloud on every bookmark with no user present). Enrichment now runs only from the foreground; the service keeps offline stale-link cleanup.
- **Accurate privacy disclosure**: the login screen no longer claims "on-device analysis guarantees total privacy". It now states OCR + token crypto are on-device while AI summaries/tags/chat use the xAI cloud, and only post text is sent on sync/analyze.
- **429 exponential backoff**: rate-limited pages now retry with exponential backoff honouring `x-rate-limit-reset`, surfacing `RateLimitException` only when the wait exceeds a 30s ceiling.

### Data layer
- **`includes`-join mapper**: bookmarks fetch + join `author_id → includes.users` (author name/handle), prefer `note_tweet.text` for long posts, expand `entities.urls.expanded_url`, and capture media `alt_text`. Added `user.fields`/`author_id` to the request; `max_results` default is now 100. Room bumped to v6 (`authorName`/`authorUsername`/`imageAltText`).
- **Named DAO queries**: `observeAll`, `search` (text/ocr/summary/title), `byCategory`, `categories`, `unenriched`.

### AI architecture
- **Device-gated generation behind an interface**: new `TextGenerator` interface with `CloudTextGenerator` (xAI), `LocalKeywordTextGenerator` (offline), and `NanoTextGenerator` (on-device, gated by `GenAiAvailability`/`FeatureStatus` + EN/JA/KO language gate + ~3k-word cap). `TextGeneratorSelector` is what gets injected and falls back to cloud whenever Nano is unavailable. Never assumes Nano is present.

### UI
- **Lifecycle-aware state**: `collectAsState` → `collectAsStateWithLifecycle` across all screens.
- **Type-safe navigation**: replaced stringly-typed routes with a `CurioDestination` enum and exhaustive `when` switching.
- **Haze glass**: `GlassScaffold` now drives blur from a single hoisted `HazeState` (`hazeSource` on content, `hazeEffect` on bars); skipped on the `Solid` tier. Compose BOM bumped to 2024.12.01.

### Testing
- Real coverage added: in-memory Room DAO test, `TextGeneratorSelector` + language-gating test (selector picks cloud when Nano unavailable), MockWebServer repository paging + 429 test, and a Compose login smoke test. Fixed the pre-existing `FakeBookmarkRepository` that no longer implemented the Phase 12 interface (unit tests didn't compile).

### Dependency injection
- **Koin wired** (the checklist's "Hilt DI **(or Koin)**"): `startKoin` in `CurioApplication` with an `appModule` exposing the graph from the single `AppContainer` composition root; repositories bound to their interfaces; `MainActivity` resolves ViewModels via Koin `by viewModel()`. Koin (pure-runtime, no annotation processor/plugin) was chosen over Hilt to avoid the unproven Hilt × AGP 9.1.1 toolchain risk while still satisfying the framework-DI requirement.

### Embeddings
- **Device-gated EmbeddingGemma behind an interface**: new `EmbeddingProvider` interface with `EmbeddingService` as the cloud impl, `OnDeviceEmbeddingProvider` (gated by `EmbeddingAvailability` — detects the on-device EmbeddingGemma/MediaPipe runtime), and `EmbeddingProviderSelector` that prefers on-device when present and falls back to cloud. The selector is injected (via Koin) into the ViewModel. The ~200MB EmbeddingGemma model itself is not bundled, but the availability gate + fallback + interface are final so the on-device model drops in without further wiring.

## [Bugfix] — Bookmark Sync Pagination & Hang
- **Fetch all bookmarks, not just 10**: `syncBookmarks` issued a single X API request capped at `max_results=10`. It now paginates through `meta.next_token` (100 per page, up to 10 pages per sync) and persists each page as it arrives, so a full library is retrieved instead of only the first 10 entries. The "NEXT PAGE" action still resumes from the saved cursor for libraries beyond the per-sync cap.
- **Stop the endless "Synchronizing…" spinner**: The sync ran Firebase pull → X API → Firebase push sequentially, and the Firestore calls (built on mock credentials) used an unbounded `awaitTask()` that could hang forever — blocking the X fetch entirely and pinning the UI on `Loading`. Firebase pull/push are now bounded by a 15s timeout (`withTimeoutOrNull`), so a stalled Firestore call no longer blocks the X sync or wedges the loading state.
- **Auto-refresh expired X access tokens**: X OAuth access tokens expire after ~2 hours. The `XAuthApi.refreshToken` endpoint and `TokenStore.getRefreshToken()` existed but were never called, so once the token expired the bookmarks API returned 401, was swallowed as a generic error, and sync reported "Synchronized successfully" while silently fetching nothing. `syncBookmarks` now catches a 401 mid-pagination, exchanges the stored refresh token for a new access token (persisting the rotated refresh token), and retries — using the same `client_id` resolution as login so the refresh is accepted. Genuine re-login is only required when the refresh token itself has expired.

## [macOS] — Desk Features & Agent Hardening
- **Bulk curation**: multi-select with a bulk panel to star, queue for Read Later, file, copy links or BibTeX, export, and delete many bookmarks at once; drag bookmarks onto a space, Unfiled, Favorites, or Read Later.
- **More ways in and out**: New Bookmark (⌘N), Load Older from X (⇧⌘R), sorting (newest, oldest, title, author), a "With Notes" scope, and export as Markdown, BibTeX, RIS, CSL-JSON, a full JSON backup, or CSV.
- **Spaces**: Edit Space keeps description, rules, and pin; names are validated. Fixed the icon picker saving SF Symbol names the shared key mapping could not resolve, which showed every Mac-made space as a generic grid.
- **Notes** autosave after a pause, on selection change, and on sign-out instead of being dropped.
- **Agent socket**: blocking I/O moved off the Swift concurrency pool; per-read timeouts plus a whole-line deadline so silent or trickling clients cannot hold the 32 slots; clean stop/restart; refuses to steal a live socket; rotating audit log with outcomes.
- **MCP**: protocol-version negotiation, JSON-RPC error codes, real tool input schemas with validation, resource templates, tool annotations, and a helper that never re-sends a request the app already received.
- **Agent API**: hostile numbers no longer trap, writes are scoped to the signed-in user's bookmarks and existing spaces, size limits, a `set_read_later` tool, and X tokens redacted from payloads.
- **Settings**: regenerate the agent token, listener status, and recent agent activity.
- **CI**: Apple jobs run on macOS 26 runners (they could never run on macOS 15) with job timeouts.

## [Hardening] — Cross-platform audit fixes (2026-10-12)
Fixes from a full audit of Android, iOS and macOS. Every fix landed with a test that failed first.

### Release check (read first)
- **Android v1.0.0 database writes can fail after a v12 → v13 upgrade.** `MIGRATION_12_13` (tag `v1.0.0`) installed `updatedAt` triggers that update their own table. Room turns `PRAGMA recursive_triggers` on, so on an upgraded install every bookmark write aborts with "too many levels of trigger recursion". Fresh v1.0.0 installs never had the triggers. Shown in Robolectric; not run on a device. The triggers are now replaced every time the database opens (`installUpdatedAtTriggers`), so the next release repairs affected installs.

### Sync and data integrity
- **updatedAt is stamped on every database, without recursion.** New rows with no stamp get the current time. A cloud pull or X sync keeps the stamp it carries. A local edit always moves the stamp forward. Merging duplicates restamps the row that is kept.
- **Cloud pull no longer blanks or loses local content (iOS).** It now follows the Android merge rules. A pulled Space id is kept only if that Space exists on this device; otherwise the bookmark arrives unfiled. This is the same on both platforms.
- **createdAt:** a local, non-zero creation date wins a cloud pull, and the cloud value only fills one that is missing (Android). Bookmarks are ordered and reordered by the date they were added, not by creation date.
- **Each sync is one transaction and only one runs at a time** (both platforms). A cancelled sync no longer drops another caller that joined it (iOS). Sync now fails with an auth error when there is no readable token, instead of reporting success.
- **Duplicate merging keeps curation.** Resolving a source folds the duplicate into the existing row (Android, which used to delete it). Merge and undo now reach the cloud mirror (iOS). Sources are matched on source type, Hugging Face kind and the trimmed id.
- **Loud store writes (iOS).** A failed write rolls back and is reported, and the cloud mirror is skipped for it. Timeouts no longer hang when the operation never finishes. A push that has timed out stops sending batches.
- **Tags are stored as a JSON array on both platforms**, read with one strict rule and the same whitespace set on both. Legacy comma-separated rows that start with a bracketed tag decode correctly.
- **iOS parity with Android:**
  - The library is ordered by the date a bookmark was added, and manual reorder swaps that date (`swapAddedAt`).
  - Older pages are anchored below the library's existing dates.
  - Source dedupe uses one key, skips blank ids, picks the oldest row as keeper, and runs in one store turn.
  - The sweeper's delete checks and deletes in one store turn, under the same rule as Android's SQL.
  - The sweeper's cloud delete is awaited, with a time limit.
  - Cloud documents owned by another account are dropped on pull.
- **Smaller fixes:**
  - Malformed X dates fall back to "now" instead of 1970.
  - The rate-limit countdown is clamped.
  - Rediscover and the weekly digest select on the date a bookmark was added.

### Link sweeper (stale-link cleanup)
- A bookmark is deleted only when both HEAD and GET return 404 or 410.
- It never touches curated bookmarks (favourite, saved for later, a note, or a Space) or bookmarks you added by hand. It checks again at delete time, using one shared rule for "still safe to delete".
- It never connects to a private address. Every redirect is checked before it is followed, at most 5 redirects are followed, and each link gets 30 seconds in total. The cleanup stops between redirects when the system cancels it.
- One address policy, identical on Android and iOS/macOS:
  - loopback, private, link-local, `.local`, `.home.arpa`, `.internal` and `.lan` hosts are refused;
  - hosts may contain only `[a-z0-9.-]` and are capped at 253 characters;
  - a shared list of test URLs, with a test pinned on each platform for the one URL the two parsers read differently.
- The macOS page-title fetch uses the same policy on the first request and on every redirect.

### Delete Local Library
- The confirmation now matches what actually happens, and the wording is identical on both platforms:
  - Bookmarks from X download again on the next sync.
  - Bookmarks you added yourself come back from cloud sync if they were synced, without the full text you typed.
  - Notes exist only on this device and cannot be recovered.
- Android backup and device-transfer rules now also exclude the database's rollback journal (`curio_database-journal`).

### Share queue, intents and export
- The share-extension queue is capped, and a payload is removed only after its bookmark is saved. Delivery is at-least-once and best-effort across processes; it is not lossless.
- Intent ownership checks, network retries, and arXiv id parsing are fixed.
- JSON backup is valid JSON for any content, on both platforms.

### macOS
- Duplicate detection: a quote post and the post it quotes are near-duplicates, not exact copies, and clusters use their weakest link.
- The agent socket gives live research a longer timeout and reports a timeout as "may still complete". Page titles lose control and bidirectional-override characters, and title downloads stop at the size cap.
- The menu-bar save and the desk's own add use one "already saved?" check.
- A bulk source-resolve run has a 120-second budget and reports how many lookups it did not reach, instead of claiming the library is up to date.

### Security-impact statements
- **Android OAuth PKCE:** the PKCE state lives in a real `SavedStateHandle` from Koin (no detached default), the challenge is cleared after use, and forged or late error callbacks are rejected; the iOS verifier is redeemed only once. *Narrows access.*
- **Token refresh (both platforms):** the stored tokens are rotated only if the refresh token that was spent is still the one stored (compare-and-set). A late refresh cannot bring back a session after sign-out or write tokens next to another account's identity, and a blank user id is rejected. *Narrows access.* Residual risk: if the Keystore or Keychain fails after X has already rotated the refresh token, the user must sign in again.
- **Android credentials the Keystore can't read:** the classification follows AOSP's own exception mapping.
  - A GCM tag mismatch or a malformed envelope drops the session, so the user is signed out.
  - Only `KeyPermanentlyInvalidatedException` deletes the key.
  - Other Keystore errors (`IllegalBlockSizeException`, `UnrecoverableKeyException`, and the rest) are treated as temporary and keep the credentials. If one happens at startup, the user stays signed in, and any call that needs the token fails until the Keystore recovers.
  - *Narrows access; no new logging of secrets.*
- **Link sweeper and macOS title fetch:** the app no longer opens a connection to loopback or LAN hosts, or to redirect targets that resolve to them. *Narrows access.* DNS rebinding is not covered.
- **Not changed, flagged for review:** the macOS `TokenStore` falls back to the login keychain. The `disable-library-validation`, `allow-jit` and `allow-unsigned-executable-memory` entitlements date from 7d62904; their reason is not recorded.
