# Wallino Reader — Codebase Overview

This file describes the project structure, conventions, and key facts to help a
coding agent work in this repository without re-analyzing the code base from
scratch each session.

## What this project is

Wallino Reader is a **fork of the open-source [wallabag iOS app](https://github.com/wallabag/ios-app).
wallabag is a self-hosted, open-source "read it later" service. This app is a
native client that talks to a wallabag server (self-hosted or wallabag.it /
Framabag) and lets users read, archive, tag, and share saved articles offline.

- Language: Swift (SwiftUI + Combine)
- Platforms: iOS / iPadOS only. The macOS target exists in the project but is
  **not supported and should be disregarded in future sessions** until further
  notice (it does not build: `App/Features/Entry/AnnotationEditMenu.swift`
  imports UIKit unconditionally).
- Min targets: iOS 17 (app target); the UI test target requires iOS 26.2+
- Xcode project: `wallino-reader.xcodeproj`

## Renaming (fork divergence)

The app was renamed from "wallabag" to **Wallino Reader** to allow a separate
App Store publication. Identifiers use the prefix `com.duoyun.wallino-reader`
(also for keychain service, App Groups, and dispatch queue labels). The share
extension target was renamed to `iOS-share_ext`. Debug builds add a `.debug`
suffix to the bundle identifier and use a separate App Group
(`group.com.duoyun.wallino-reader.debug`) so debug and production never share
data; `WallabagAppGroup.identifier` derives the correct group at runtime.

## Monetization & removed upstream features

The app targets a **self-hosted wallabag backend only** and has no
subscriptions. The following upstream features were removed:

- **Auto-renewable subscription** ("wallabag Plus") — deleted (`App/Features/WallabagPlus/`).
- **RevenueCat SDK** — removed entirely; no third-party purchase handling.
- **ChatGPT / AI** ("Synthesis" and "Suggest tag", `App/Features/AI/` plus the
  `GPTBACK_KEY` backend and the `swift-openapi-*` packages) — removed. AI-driven
  auto-tagging is planned to be re-added later via Apple Intelligence.

Tips/donations remain as a one-time in-app purchase, implemented with native
**StoreKit 2** (`App/Features/Tip/`). The product is `tips1` (consumable),
defined in the `App/WallinoStoreKit.storekit` StoreKit test configuration.

## Top-level layout

| Path | Purpose |
| --- | --- |
| `App/` | Main iOS app target (`Wallino Reader`): views, view models, entities, DI. |
| `iOS-share_ext/` | Share extension target (`iOS-share_ext`): SwiftUI share sheet that adds entries (links or PDFs) with mark-as-read, favorite, and tag selection. |
| `Intents/` | Siri/Shortcuts intents (`WallabagIntent`, `AddEntryIntent`). |
| `macOS/` | macOS app target (minimal — only `Info.plist`). Unsupported; disregard. |
| `WallabagKit/` | Local Swift package: pure API client for the wallabag REST API. |
| `SharedLib/` | Local Swift package: shared utilities (Keychain, UserDefaults, RetrieveMode). |
| `wallabagTests/` | iOS unit tests. |
| `Tests iOS/`, `Tests macOS/` | Per-platform test targets (Info.plist only). The macOS one is unsupported; disregard. |
| `fastlane/` | CI / App Store release tooling (`beta`, `release`, `upload_screenshots`). |
| `media/`, `instructions_1.md` | Local assets and task notes; UI-test "plain" screenshots land in `media/screenshots/<locale>/` (all git-ignored). |
| `App/Resources/terms_privacy/` | Bundled legal HTML documents (`terms.html`, `privacy.html`) displayed in-app via `HTMLViewerView`. |
| `.swiftlint.yml`, `.swift-version`, `.swiftversion` | Tooling config. |
| `Config.xcconfig` | Build configuration (git-ignored). |

## Share extension (`iOS-share_ext/`)

- `ShareViewController.swift` is a thin UIKit bridge that hosts a SwiftUI
  `ShareView` via `UIHostingController`, extracts the shared item, and calls
  `completeRequest`/`cancelRequest` on `extensionContext`. It resolves the item
  from (in order) a `public.file-url` attachment, a `com.adobe.pdf` attachment
  (file URL or raw `Data`), the JavaScript-preprocessing property list
  (`href`/`title`/`contentHTML`), a `public.url` attachment, or a
  `public.plain-text` attachment — the latter is common for newspaper apps whose
  shared "text" embeds the URL; URLs are pulled out with `String.detectedURLs`.
  Any number of URLs is accepted. When no title is supplied,
  `NSExtensionItem.attributedContentText` is used as a fallback (trimmed and
  capped at 200 characters). Loose item types are normalized by
  `SharedItemParser` (URL / NSURL / Data / String).
- **PDFs:** a shared `file://` PDF (also when it arrives as a `public.url`, a JS
  `href`, or a `file://` token in plain text) is copied into the extension's
  temporary directory with `PDFImportFile` and converted on the device with
  `PDFTextExtractor` (`maxOCRPages: 25`, since share extensions have less memory
  headroom than the app). Non-PDF files fail with "Only PDF files can be
  imported". Overlong PDFs ask for confirmation before the truncated text is
  used. The temp file is deleted after saving, after a failed conversion, and on
  cancel.
- `ShareView.swift` / `ShareViewModel.swift` provide the form (mark-as-read,
  favorite, tag multi-select with search and inline tag creation). Save issues
  one `POST /api/entries` per detected URL, applying the same options to each.
  When the server content is unusable and the device repair also fails, only
  that URL's entry is deleted, the sheet stays open, and an error is shown.
  URLs that were already saved are skipped on retry so they are not duplicated.
  In PDF mode the sheet shows a PDF icon with the file name and page count
  instead of the URL, plus editable `Title` and optional Domain name fields
  (`EntryLink` builds the fake `https://<host>/pdf/<uuid>` URL), and posts a
  single entry with the converted HTML. The server-side repair step
  (`ArticleFetcher`) is skipped for PDFs.
- The extension links only `WallabagKit` and `SharedLib` (no CoreData/Factory);
  it talks to the wallabag REST API directly and reads credentials from the App
  Group (`WallabagUserDefaults`). Mark-as-read/favorite/tags are sent as
  `archive`/`starred`/`tags` on the add request.
- Its `NSExtensionActivationRule` accepts pdf, image, url, and `public.plain-text`
  attachments (any match, not exactly one).
- It reuses the app's `Localizable.strings` (all 12 registered languages) via a
  shared `PBXVariantGroup`.

## Article content fetching (server fetch failures)

wallabag fetches and extracts articles on the **server** (graby). When that fails
— anti-bot walls, paywalls, stale `graby-site-config` — the server stores its
`wallabag.fetching_error_message` ("wallabag can't retrieve contents…") as the
entry content; the app is otherwise just a client. To work around this, the app
fetches the article from the **device** and hands the raw HTML to the server,
which still runs its own extraction on the supplied HTML.

- `SharedLib/.../Features/ArticleFetch/ArticleFetcher.swift` — device fetch
  (`URLSession`, Safari User-Agent plus browser-consistent `Accept`,
  `Accept-Encoding`, `Sec-Fetch-*`, `Upgrade-Insecure-Requests` headers, 30s
  timeout), `og:title`/`<title>` scraping, and `ArticleContent` detection
  (`isFetchingError`, `isUnusable`, `isLikelyJavaScriptShell`, `isAccessBlocked`,
  `visibleText`). The fetcher throws `.noReadableContent` for JavaScript-only
  shells (for example PressReader) or pages with fewer than 30 visible body
  characters, and `.accessBlocked` when a 200 response is an anti-bot block page.
  Shared by app + extension.
- `SharedLib/.../Features/ArticleFetch/RenderedArticleFetcher.swift` — hidden
  `WKWebView` fallback (`ArticleRendering` protocol) for sites that serve only a
  teaser to non-JS clients (SCMP). `ArticleFetcher.fetch` escalates to it only
  when the plain HTML is thin (`ArticleContent.isThin`, floor
  `minimumVisibleTextLength` = 3000 visible characters), and uses its result
  only when the visible text is strictly longer, so the fallback can improve but
  never downgrade the content. `isThin` is deliberately separate from
  `isUnusable`: genuinely short articles must not show "Article unavailable".
  `PageRenderer` keeps itself registered in a static table until it finishes,
  because `WKWebView` holds its `navigationDelegate` weakly; without that the
  renderer deallocates right after `load` and the continuation never resumes
  (the add-entry flow stayed on "submitting…" forever). Its overall timeout is
  the only thing that ends the fetch when the web content process dies.
- `ArticleContent.isAccessBlocked` catches Akamai/TollBit block pages (for
  example The Telegraph) that a server-side fetch receives instead of the
  article. They look like readable text, so the other checks miss them. Markers:
  `ak_ref_id`, `akamai reference number`, `tollbit.dev`, "unusual activity on
  this connection", "not authorized to access this content". It also catches
  short plain-text CDN/WAF bodies such as Fastly's 9-byte `Forbidden` (The
  Guardian). That check only inspects bodies up to 500 characters and requires
  an exact phrase match (`forbidden`, `403 forbidden`, `access denied`, ...),
  because the same words occur in real article text and the full fetched
  article must not be flagged. It is part of `isUnusable`, so every
  repair/refetch path picks it up automatically.
  Possible follow-up if this proves insufficient: fetch on the device *before*
  the `POST /api/entries` and pass `content`/`title` on the add request, so the
  server never stores its blocked response in the first place (costs one extra
  device request per add).
- `WallabagSession.addEntry(url:)` auto-repairs failed content after `POST
  /api/entries`; `WallabagSession.repairContent(entry:)` does the same for an
  existing entry. Both send the HTML via `PATCH /api/entries/{id}.json` with
  `content` (plus `title`); wallabag treats that as manual content, skips the
  server fetch, and runs `cleanupHtml`/extraction on it. When the device repair
  also fails, the new entry is deleted and `WallabagError.articleUnavailable`
  is thrown. `repairContent(entry:)` throws instead of returning silently.
- Repair paths trigger on `ArticleContent.isUnusable` and skip the PATCH when
  the device fetch throws, so a JS-only page cannot overwrite the server entry
  or its title with a shell. The share extension applies the same fallback after
  its per-URL `POST` and deletes the unusable entry when the repair fails.
- Repair failures are shown to the user: `AddEntryView` alerts on
  `AddEntryModel.errorMessage`, and `MainView` shows a global alert bound to
  `AppSync.lastFetchError` (used by refetch and by the pending-repair queue).
- Pending repairs: before fetching, the add paths write the entry id to
  `WallabagUserDefaults.pendingContentRepairEntryIds` (App Group). It is cleared
  after a successful repair, after the broken entry is deleted, or when the
  content is already usable. `AppState.initSession()` triggers a sync when the
  queue is non-empty, and `AppSync.processPendingContentRepairs` repairs the
  entries after `synchronizeEntries`. A failed repair keeps the id queued and
  sets `lastFetchError`; ids that a completed sync does not return are dropped.
- The entry "Refetch" action (entry toolbar menu + entry-row long-press context
  menu) tries the server `PATCH /api/entries/{id}/reload` first and falls back to
  the device fetch when it fails or content is still unusable. A failed device
  fetch sets `AppSync.lastFetchError`.
- When `entry.content` is unusable, `EntryView` shows an "Article unavailable"
  view with "Open in Safari" and "Refetch" instead of a blank reader.
- `WebView` reloads when `entry.content` changes so a refetch/repair is visible.

## App architecture (`App/`)

- **Entry point:** `App/WallinoApp.swift` (`@main`). Sets up the DI container
  singletons, injects environment objects/values, wires up scene phase handling,
  and the (unsupported) macOS "Refresh entries" command.
- **Dependency injection:** uses the **Factory** library (`App/Lib/DependencyInjection.swift`).
  All shared services are registered as `Factory<...>` singletons on `Container`,
  then injected via `@Injected` / `@InjectedObject` / `Container.shared.*`.
- **Core Data:** `App/Lib/CoreData.swift` (persistence), entities in `App/Entity/`
  (`Entry`, `Tag`, `Annotation`, `Podcast`). Models live in `App/Resources/wallabag.xcdatamodeld`
  and `wallabagStore.xcdatamodeld`. `wallabagStore.xcdatamodeld` is versioned for
  lightweight migration — annotations were added in `wallabagStore 3.xcdatamodel`.
- **State / services (`App/Lib/`):**
  - `AppState` — session/registration state.
  - `WallabagSession` — OAuth session against the server. Renews the access
    token with the OAuth `refresh_token` grant (`refreshSession()`), falling back
    to the password grant; authenticated mutations go through
    `performAuthenticated`, which re-authenticates and retries once on an auth
    failure.
  - `AppSync` / `CoreDataSync` (`App/Features/Sync/`) — server sync.
    `AppSync.requestSync()` is `@MainActor` and ignores a second call while a
    sync is running (`inProgress`), so overlapping foreground, pull-to-refresh
    and button triggers cannot stack. All `backgroundContext` work runs through
    `backgroundContext.perform`, and entry/tag/annotation objects never cross
    queues. `CoreDataSync` captures the entry id and flags on the main queue
    before the network task, and a change that only touches `screenPosition`
    (read progress) is not pushed to the server.
  - `Theme`, `LightTheme`, `ThemePalette`, `ThemeSurface` (see "Appearance &
    light themes (sepia)" below), `WallabagError`, etc.
- **Features (`App/Features/`)**: one folder per feature area — `Entry`, `Tag`,
  `Registration`, `Router`, `Search`, `Setting`, `Player`, `Tip`,
  `BugReport`, `About`, `PasteBoard`, `Error`, `Haptic`, `Sync`. The `About`
  feature includes `HTMLViewerView` for displaying bundled legal HTML documents
  (terms & conditions, privacy policy). Annotations
  live inside the `Entry` feature (`WebView.swift`, `AnnotationEditMenu.swift`,
  `AnnotationEditorView.swift`, plus the
  `App/Resources/html-ressources/annotation.{js,css}` web-view assets).
- **Add entry:** `App/Features/Entry/Add/` (`AddEntryView`/`AddEntryModel`) has an
  `Url` mode, a `Text` mode and a `PDF` mode. `Url` is the default: it extracts URLs with
  `String.detectedURLs`, creates one entry per URL, and ignores the surrounding
  text. `Text` converts pasted text to HTML (first line as the title, blank-line
  separated paragraphs as `<p>`, single newlines as `<br>`) and creates one
  entry. Text mode has an optional Domain name field.
  Wallabag does not accept `domain_name` on create or update; the server derives
  it from the entry URL host. The app therefore builds a fake URL
  `https://<normalized-host>/text/<uuid>`, falling back to
  `https://wallino.local/text/<uuid>` when the field is empty or invalid. The
  UUID keeps entries unique. Domain input accepts scheme-less hosts, `www.`,
  `http://`/`https://`, paths, and ports. The fake URL path is not a real article,
  so opening it in Safari may 404. The text editor uses an overlay on a
  fixed-height container so the `Form` row cannot grow with the pasted text;
  both inputs show an accent-colored focus outline.
  `PDF` opens the Files app via `.fileImporter` (only `UTType.pdf`), converts the
  picked PDF to HTML on the device with `SharedLib`'s `PDFTextExtractor` and
  creates one entry per PDF. Title comes from the PDF metadata and falls back to
  the file name; the fake URL is `https://<normalized-host>/pdf/<uuid>`. PDF mode
  has the same optional Domain name field. Conversion runs in the background with
  a page progress indicator, the file name and page count are shown once picked,
  and Submit is enabled only after the conversion finished. Once converted, the
  entry title is shown in an editable `Title` field (seeded with the detected
  title, falling back to it again when the field is emptied). When the PDF text is
  longer than the extractor's limit (400k characters), a confirmation dialog asks
  before importing the truncated text plus a localized "The remaining PDF text was
  not imported." notice.
- **Navigation:** custom `Router` (`App/Features/Router/`) with `RoutePath` enum
  (includes `.terms`, `.privacy` for legal document views) and
  a `RouteSwiftUIExtension`. Main tab view is `App/Features/MainView.swift`
  (Entries + Tags tabs; the Tags tab uses a separate navigation path `tagsPath`).

## Appearance & light themes (sepia)

SwiftUI's `ColorScheme` is a closed enum with only `light` and `dark`, so sepia
is modelled as a second *light* theme instead of a third color scheme.

- `App/Lib/Theme.swift`: `Theme` (`auto`, `light`, `dark`) drives
  `.preferredColorScheme`.
- `App/Lib/LightTheme.swift`: `LightTheme` (`light`, `sepia`). Every case is a
  light appearance; each carries its palette and the article reader stylesheet
  (`articleStyleSheet`: `sepia.css`, or `nil` for the default look).
- `App/Lib/ThemePalette.swift`: semantic colors (`background`,
  `groupedBackground`, `surface`, `chipBackground`) plus the `\.palette`
  environment value. `standard` uses dynamic system colors, so dark mode and the
  default light look stay unchanged. The sepia `background` is `Color("Sepia")`
  from the asset catalog (`#F4ECD8`), and `sepia.css` mirrors that tone.
- `App/Lib/ThemeSurface.swift`: `.themed()` resolves the palette and paints the
  app background. It is applied to `MainView()` **before** the
  `environmentObject` injections in `WallinoApp`; applied outside them the
  modifier cannot see `AppSetting` and the app crashes at launch.
- `AppSetting.activeLightTheme(for:)` / `palette(for:)` decide what is active: a
  forced `.light` theme always uses the selected light theme, `.auto` follows the
  interface style, `.dark` never applies sepia.
- Settings UI: `App/Features/Setting/ThemeView.swift` (`NavigationLink` from
  `SettingView`). Both pickers use `.pickerStyle(.inline)` with
  `.labelsHidden()`, otherwise the picker label renders as an extra first row
  below the section header. The light theme section is hidden while the theme is
  dark.

Screen rules, both verified against the running app:

- `.scrollContentBackground(.hidden)` must be applied to the `List`/`Form`
  itself. On a wrapper around the list it does nothing and the list keeps its own
  opaque background on top of the palette color.
- `.listRowBackground(palette.surface)` must be applied to each row view
  (`NavigationLink`, `Toggle`, `Picker`, `Button`, `Text`, `TextField`). Applied
  to the `List`/`Form` it is ignored and the rows keep the system color.
- Use `palette.groupedBackground` for `Form` pages and `palette.background` for
  plain screens and `.inset` lists. Rows and cards use `palette.surface`, tag
  chips `palette.chipBackground`.
- Reader: `sepia.css` is linked through the extra `%@` slot in
  `App/Resources/html-ressources/article.html` and passed with
  `WKWebView.load(content:justify:themeStyleSheet:)`. `WebView` reloads an open
  article when the content or the active light theme changes.
- System-owned chrome (context menus, glass toolbars) keeps the system
  appearance. WebKit renders the CSS paper tone slightly lighter than the native
  palette, which can show as a faint edge where an article meets the nav bar.
- Localization keys: `"Theme"`, `"Auto"`, `"Light"`, `"Dark"`, `"Light theme"`,
  `"Sepia"`, `"Default Light Theme"` (all 12 registered languages).
- Tests: `wallabagTests/Features/Setting/AppSettingThemeTests.swift` covers the
  light/dark/auto resolution and the reader stylesheet mapping.

## Read progress persistence

The reader remembers how far the user scrolled through an entry, so an article
reopens at the same scroll position after the app was backgrounded or
terminated.

- `Entry.screenPosition` (Core Data) stores the read progress as a fraction in
  0.0...1.0 (not a pixel offset). The `readProgress` accessor on `Entry` reads
  and writes it, clamping to 0...1; legacy pixel offsets (> 1.0) are treated as
  unknown and reset to 0.
- `WebView` (`App/Features/Entry/WebView.swift`) saves the fraction in
  `scrollViewDidEndDragging` (when not decelerating) and
  `scrollViewDidEndDecelerating`, via `saveProgress`, which writes the entry and
  saves the context only when there is actually scrollable height. It also saves
  when the scene leaves the foreground (`.inactive`/`.background`), so a scroll
  that ends without a callback is not lost.
- WebKit resets the scroll view offset when the app is resumed without a page
  reload, and no `didFinish` fires. `WebView` therefore watches `scenePhase` and
  on `.active` re-applies `readProgress` after a short delay (three checks within
  one second). It only restores when `readProgress > 0` and the current offset is
  at the top, so an already positioned reader is never scrolled up by a stale
  offset (the upstream #370 bug).
- On `didFinish`, `webViewToLastPosition` restores the position by setting the
  content offset to `readProgress × scrollableHeight` (non-animated). It retries
  up to 40 times (50 ms apart) until the content is laid out, then gives up.
  `scrollableHeight` includes the adjusted content insets, so the fraction is
  measured from the top of the content rather than the raw offset.
- The progress is not reset when the entry is marked read; it persists across
  archive/unarchive.

## API client (`WallabagKit/`)

Pure Swift package (no external deps) generated/structured around the wallabag
REST API. `WallabagKit.swift` is the main entry; `Endpoint/` holds per-resource
endpoints (`WallabagEntryEndpoint`, `WallabagTagEndpoint`, `WallabagAnnotationEndpoint`,
`WallabagOAuth`, `WallabagConfigEndpoint`); `Model/` holds `WallabagEntry`,
`WallabagTag`, `WallabagAnnotation`, `AnnotationRange`, `WallabagAnnotationCollection`,
`WallabagToken`, `WallabagConfig`, `WallabagCollection`. `WallabagKit` also exposes
`fetchAnnotations(for:)` for `GET /api/annotations/{entry}.json`,
`requestTokenWithRefreshTokenAsync(...)` for the OAuth `refresh_token` grant, and
`delete(to:)`, which sends a DELETE and checks only the status code (no body
decoding, since DELETE responses may be empty/204). `WallabagKitError`
distinguishes authentication failures (`isAuthenticationFailure`).

## Annotations

wallabag annotations (highlight + note on an article) are fully supported —
create, display, edit, delete — and synced with the server.

- **Core Data:** `Annotation` entity (`App/Entity/Annotation.swift`) with a to-one
  `entry` relationship (inverse of `Entry.annotations`, to-many cascade). `ranges`
  is stored JSON-encoded as `[AnnotationRange]` in a `Binary` attribute (via the
  `rangesArray` accessor). Added in `wallabagStore 3.xcdatamodel`.
- **WallabagKit:** `WallabagAnnotationEndpoint` (get/add/update/delete) plus the
  `WallabagAnnotation`, `AnnotationRange`, `WallabagAnnotationCollection` models.
- **Sync:** `AppSync.synchronizeAnnotations()` fetches `/api/annotations/{entry}.json`
  per entry (N+1 — there is no bulk endpoint) and upserts/deletes locally.
- **Reader UI:** the article renders in a `WKWebView` (`WebView.swift`) with helper
  JS/CSS in `App/Resources/html-ressources/annotation.{js,css}` (loaded by
  `article.html`). Selecting text shows "Add annotation" in the native edit menu
  (added by swizzling `WKContentView.buildMenuWithBuilder:` in `AnnotationEditMenu.swift`),
  which highlights the selection and posts `{type: "showAdd", quote, ranges}` to
  Swift. Tapping a highlight posts `{type: "showEdit", id, text, quote}`. Both open
  a native SwiftUI sheet — `AnnotationEditorView` (`AnnotationEditorView.swift`),
  modes `.add`/`.edit`, `.medium`/`.large` detents, title "New annotation" / "Edit
  annotation", Cancel/Save toolbar buttons, a "Selected text" section, an
  "Annotation" text editor, and a Delete button in edit mode. The JS ↔ Swift bridge
  is a `WKScriptMessageHandler` named `"annotation"`; Swift calls back into JS via
  `window.__wallinoOnAnnotationAdded`, `__wallinoOnAnnotationUpdated`,
  `__wallinoOnAnnotationAddCancelled`, and `__wallinoRemoveAnnotation`.
- **Range format:** annotation `ranges` match the wallabag web app's `xpath-range`
  format — an XPath **relative to the `<article>` element** (e.g. `/p[1]`) plus an
  element-wide character offset (summed across descendant text nodes), with
  `endOffset` "one past the end". This is what makes highlights interoperable with
  the web app; do not change it casually.
- **Edit/delete:** `WallabagSession.update(annotation:id:text:)` /
  `delete(annotation:id:)` hit `PUT`/`DELETE /api/annotations/{id}`. Deletion uses
  `WallabagKit.delete(to:)` and only removes the local highlight/Core Data object
  after the server call succeeds; failures are logged. Empty annotation text is
  allowed (highlight-only annotations).
- **Debug helper:** the Settings "Annotations" section (DEBUG builds only) exposes
  "Delete All Annotations", which removes every annotation both locally and on the
  server via `WallabagSession.deleteAllAnnotations()` (runs off the main queue).

## Tags

- **Server behaviour:** `GET /api/tags` only returns tags attached to at least one
  entry of the user. Orphan tag rows can still exist in the server database (the
  API untag and entry-delete endpoints do not clean them up), but they are
  invisible to clients.
- **Sync:** `AppSync.synchronizeTags()` treats the `GET /api/tags` response as
  authoritative: it upserts returned tags, deletes every local `Tag` whose ID is
  not in the response, and rebuilds its in-memory tag cache. A failed fetch
  leaves local tags untouched.

## Shared library (`SharedLib/`)

- `Lib/WallabagUserDefaults.swift` — typed `UserDefaults` access; also defines
  `WallabagAppGroup.identifier`, which derives the App Group
  (`group.com.duoyun.wallino-reader` or `.debug`) from the bundle identifier.
  `@Setting` and `@Password` use it so debug and production stay isolated.
- `Lib/KeychainPasswordItem.swift` — keychain storage (password, keyed by the App
  Group as access group).
- `Extension/String.swift` — string helpers, including `detectedURLs`, which uses
  `NSDataDetector` to extract unique http/https URLs from arbitrary text (ignores
  mail/phone links, normalizes scheme-less domains to https). Shared by the app's
  Add-entry field (`AddEntryModel`) and the share extension.
- `Features/RetrieveMode/` — the "all / archived / starred" retrieval mode used
  for filtering entries.
- `Features/ArticleFetch/` — `ArticleFetcher` (device-side HTML fetch + title
  scraping) and `ArticleContent` detection (`isFetchingError`, `isUnusable`,
  JavaScript-shell detection, anti-bot block-page detection, visible-text
  extraction); the fallback used by the
  app and the share extension when wallabag can't retrieve content.
- `Features/PDFImport/` — `PDFTextExtractor`, converts a PDF file into an HTML
  fragment for a wallabag entry. It reads the PDF's text layer (PDFKit line
  selections, two-column aware reading order, de-hyphenation) and falls back to
  Vision OCR for pages without extractable text (capped at 50 OCR pages). It
  reports per-page progress and flags truncation at its length limit.
  `PDFImportFile` prepares picked/shared PDFs: validates the file (extension plus
  a `%PDF` header check), copies it out of its security scope into a temporary
  file (or writes raw PDF `Data`), and reports `.notAPDF`/`.unreadable`. Used by
  the app's Add-entry `PDF` mode and the share extension.
- `Features/EntryLink/` — `EntryLink`, builds the placeholder entry URLs and
  titles for locally created entries: `normalizedHost` (accepts scheme-less
  hosts, `www.`, paths, ports), `fakeURL(domainName:kind:)` for `text` and `pdf`
  entries (`https://<host>/<kind>/<uuid>`, falling back to `wallino.local`), and
  `title(_:fallback:)` (edited title, else the detected one). Shared by the app
  and the share extension so both produce identical URLs.

## Localization

UI strings **must always be localized**. English source is `App/Resources/en.lproj/Localizable.strings`.
There are ~28 language folders under `App/Resources/*.lproj`. When adding UI
strings, add the key to `en.lproj` and backfill all other languages to keep the
key sets in sync. Currently, only 12 languages are registered. When changing, adding or deleting localization key value pairs, only the 12 languages should be included. The About section keys are: `"Project page"`, `"Based on Maxime Marinel's Wallabag for iOS"` (includes Wallabag server developer credits), and `"Forked & developed by Dominik Butz"`.

## Tests

- iOS unit tests: `wallabagTests/` (organized by feature, e.g. `Features/Router/RouterTests.swift`).
  `Features/Entry/Add/AddEntryModelTests.swift` covers text-to-HTML conversion,
  domain normalization, and fake URL generation for text and PDF entries.
  `Features/Setting/AppSettingThemeTests.swift` covers the theme resolution
  (light, dark, auto) and the reader stylesheet of the sepia light theme.
  `Features/Entry/EntryReadProgressTests.swift` covers the `readProgress`
  clamping and the legacy pixel-offset handling.
- `WallabagKit/Tests/WallabagKitTests/` for the API client (e.g. add/update
  request bodies carry `content`/`title`).
- `SharedLib/Tests/SharedLibTests/` for shared utilities
  (e.g. `Features/ArticleFetch/ArticleFetcherTests.swift` for title scraping,
  `ArticleContent.isFetchingError`, anti-bot block-page and short plain-text
  block-body detection (including the "forbidden" false-positive guard), and
  JavaScript-shell detection, and
  `Features/PDFImport/PDFTextExtractorTests.swift`, which builds PDF fixtures with
  Core Graphics for reading order, two-column pages, hyphenation, escaping,
  truncation, and the Vision OCR fallback, plus `PDFImportFileTests` and
  `Features/EntryLink/EntryLinkTests.swift` for file preparation and URL building).
- UI tests: `WallinoReaderUITests/` (target `WallinoReaderUITests`, min iOS 26.2).
  `WallinoReaderUITests.swift` contains five tests — `testEntryList`, `testEntryDetail`,
  `testEntryDetailMenu`, `testEntryDetailAI`, `testTagsList` — which drive the app and
  save "plain" screenshots to `media/screenshots/<locale>/<device>-<name> plain.png`
  (git-ignored). The locale folder is derived from the app's localized "Entries" tab
  (`Entries`→en-US, `Einträge`→de-DE, `Articles`→fr-FR), overridable via the
  `SNAPSHOT_LOCALE` env var; set the language in the scheme's Run/Test App Language.
- UI-test hooks: the app is launched with `-skipLogin` (bypass registration) and
  `-uiTesting`; `AppState.initSession()` returns early on `-uiTesting` so no session
  refresh/sync/Core Data writes run during tests (avoids `_PFObjectIDFastHash64` crashes
  during XCUITest accessibility snapshots).
- UI-test accessibility identifiers: `entry_list`, `entry_detail`, `entry_option_menu`,
  `ai_actions_menu`, `tags_list`.

## Conventions & tooling

- **Swift version:** `.swift-version` = 5.9; packages use `swift-tools-version:5.7`.
  (`.swiftversion` still says 5.3 — legacy/ignore.)
- **SwiftLint:** config in `.swiftlint.yml` (line length 300, `force_try` warns,
  `trailing_comma` disabled).
- **Fastlane:** `fastlane/Fastfile` lanes:
  - `beta` — build + upload to TestFlight.
  - `release` — increment build number, build the App Store IPA, upload the latest version to
    App Store Connect with metadata only (no screenshots, no review submission). Metadata is
    limited to en-US/de-DE/fr-FR via `filtered_metadata_path` (temp dir symlinking only those
    locale folders + non-localized root files). Submit for review manually in ASC.
  - `upload_screenshots` — screenshots + metadata only (no binary, no submission). Final artboards
    go in `fastlane/screenshots/<locale>/` at exact ASC resolutions (folder = locale, pixel
    resolution = device slot).
  - plus `test`, `setversion`, `incrementbuildnumber`. ASC API key from `fastlane/.env`.
- **Code style:** follow existing patterns — MVVM-ish (a `*View` plus a
  `*ViewModel`), DI via Factory, no hardcoded UI strings, no external SDK
  dependencies beyond Factory.
