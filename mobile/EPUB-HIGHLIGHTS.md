# EPUB reading and text highlights

Build 11 adds an optional horizontal native paper-curl mode alongside vertical scrolling; see [EPUB-PAGE-CURL.md](EPUB-PAGE-CURL.md). Highlight identity and persistence are shared across both modes.

Build 10 adds **Read EPUB and highlight** beside the EPUB format in book details. Downloading then opens the EPUB directly; existing offline EPUBs open from Offline library. Long-press/drag to select text and tap Yellow, Green, Blue or Pink. Highlights can be revisited or deleted from the list. Pencil hand-drawing remains a separate PDF action. EPUB text highlights require no PDF conversion and do not change the primary-format preference.

The iPad reader bundles the same EPUB.js and JSZip engines already used by the Web reader. WKWebView runs with a nonpersistent website store, no account cookies, local app-owned assets and disabled EPUB scripted content. Original book data is supplied directly by the app. Book text, internal links, vertical reading, font-size controls and reading position are available offline; the network is used only by the native authenticated annotation client. Current reader limit: EPUB archives smaller than 50 MB. DRM-protected EPUBs are unsupported. Third-party licenses are bundled with the engines.

A highlight contains a UUID, EPUB CFI range, selected text and palette color. Anchors follow text rather than screen rectangles. Both Web and iPad render EPUB.js highlight layers after reflow. Storage is separated by server/account/book UUID/served EPUB SHA-256. Downloading uses the original inline `/show/<id>/epub` endpoint shared with Web, including its existing nondestructive container-repair cache if applicable; export/download metadata rewriting cannot silently change the annotation identity. Older local EPUB bytes may need re-downloading before cloud sync, and their local highlights remain preserved.

Native local data is atomically written under Application Support/EPUBHighlights/v1 before any network write. Offline edits survive app restarts. Sync checks the book UUID and file hash, fetches the current revision and uses compare-and-swap plus a durable mutation UUID. Independent additions/deletions are merged; conflicting edits to the same highlight retain the local copy and report a conflict. Text remains data and is displayed with textContent, not HTML. Web uses the same palette/selection UI and a per-user/book/file local cache.

## API and deployment

- GET `/api/annotations/v1/books/<id>/epub`: current book UUID and served EPUB digest.
- GET `/api/annotations/v1/books/<id>/epub/<digest>/highlights`: current user snapshot.
- PUT the same URL: `schema_version:1`, `base_revision`, UUID `mutation_id`, `items`.

Viewer authentication, current book access and CSRF apply. The immutable revision stream is separate from PDF/PencilKit, in `/config/epub-annotations-v1.sqlite`. Invalid CFI ranges, duplicate IDs, unknown colors, oversized text and payloads are rejected. Limits: 2,000 highlights, 2,000 characters per selection, 2 MB request. Changed file versions return 409. Existing PDFs, EPUBs and PDF annotations are never rewritten.

Deployment adds read-only bindings for `epub_annotations.py`, `templates/read.html`, `static/js/reading/epub.js`, `epub-highlights.js` and `epub-highlight-sync.js` in the existing CWA service. Application registration is in `cps/main.py`. No image upgrade is involved.

## Verification

Physical iPad, actual saved account, book 171 (Pride and Prejudice): EPUB download digest matched the service, the bundled engine rendered the book, a real DOM text range enabled the color action, selected text reached the live server, font-size reflow kept a visible SVG highlight, a new reader without a network client restored the highlight, offline UI deletion persisted and later synchronized. Test highlights were removed and preexisting highlights were preserved. These checks generate DOM selections inside the app; physical finger long-press/selection handles have not been exercised.

The actual Web EPUB.js reader was exercised in Edge against an isolated loopback API: text selection enabled colors; green highlighting saved, survived browser refresh and was deleted through the list. Production authentication/publication was verified through the iPad session, without exporting credentials. Swift tests cover three-way merge, retries, conflicting edits, duplicate IDs, offline engine packaging and inline EPUB MIME validation; server tests cover CAS, idempotent replay, ownership/book/file isolation, deletion and input bounds.
