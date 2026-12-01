# PDF handwriting v1 — iPad and Web

Implements the first end-to-end slice of issue #2. iPad uses PencilKit with a solid pen, color, width, bitmap eraser, page clear, local editable persistence and explicit Sync. Web uses the existing PDF.js reader and a non-interactive SVG image layer with hide/show and refresh. No source PDF is rewritten.

## Identity and coordinates

Annotations are scoped to authenticated user, Calibre book UUID, SHA-256 of the original PDF, and zero-based page. PDF reading downloads now use `/show/<id>/pdf` to match the original bytes served to Web; the export download route may rewrite metadata. Older downloaded copies with a different digest remain local and cannot publish annotations against the current original. Re-download from book details when the UI reports this mismatch.

Geometry v1 uses effective crop box `[minX,minY,maxX,maxY]`, unrotated width/height in PDF points, intrinsic rotation, and `coordinate_system: crop-top-left-unrotated-v1`. iPad maps three crop-box points through PDFKit's actual page-to-overlay transform; Web composes the current PDF.js viewport transform with the inverse zero-rotation viewport transform. Intrinsic rotation, user rotation, crop origins, zoom and viewport changes are therefore applied consistently.

## Wire contract

- `GET /api/annotations/v1/books/<id>/pdf`: book UUID, current SHA-256, page count and geometry.
- `GET .../pdf/<sha256>/pages`: latest revisions for this user's annotated pages.
- `GET .../pdf/<sha256>/pages/<page>`: editable drawing and SVG from one revision, or revision 0.
- `PUT .../pdf/<sha256>/pages/<page>`: JSON with `schema_version: 1`, `base_revision`, unique UUID `mutation_id`, exact geometry, base64 `drawing`, and inert vector `svg`. Uses the standard login session, CSRF header and referer.
- `GET .../pages/<page>/svg?revision=<n>`: the specific immutable revision, as an SVG image with sandbox CSP and no external resources.

Both representations are stored in one immutable SQLite envelope in `/config/pdf-annotations-v1.sqlite`. `BEGIN IMMEDIATE` protects compare-and-swap publication. Duplicate mutation IDs with identical payloads are idempotent; changed payloads cannot reuse a mutation ID. Stale base revisions return 409 and cannot replace the current head. Old retries return their original acknowledged revision without moving the head backwards. Changed PDFs return `pdf_version_changed`.

The server treats PencilKit data as opaque bytes. SVG validation only accepts a small set of inert vector elements/attributes, rejects DTD, scripts, foreign objects, external references and unsupported resource loads. GETs check current PDF identity and library access, including SVG requests. Limits: 16 MB request, 4 MB SVG, approximately 8 MB editable drawing.

## Editable data and vector display

Local data lives under Application Support/Handwriting/v1, separated by server, username, book UUID and PDF hash. It is written atomically, kept across offline use, and flushed on close/background. Sync preserves pending mutations on failure and surfaces conflicts. Explicit conflict resolution keeps a local recovery copy; server revision history is immutable.

PencilKit content is limited to its iPadOS 17 content version. The solid-pen exporter samples only the visible handwriting (not the PDF) at quarter-point resolution and traces filled vector contours. The SVG contains paths, not embedded images. This deliberately uses the actual PencilKit-rendered pressure/erasure result rather than assuming centerline width equals displayed ink width. Complex brush textures, OCR, and annotated PDF export are excluded. Build 9 adds an independent structured desktop editing stream; see CLOUD-CONVERSIONS.md. Contour approximation and antialiasing are bounded by the sampling resolution; this is not an exact analytic reproduction of all PencilKit ink types.

## Verification and limits

- 37 Swift connection/download tests passed, including original PDF endpoint, CSRF, conflicts and changed-file errors.
- 13 server behavioral tests passed locally and in the production image's Python runtime, with synthetic PDFs and isolated SQLite stores. They cover ownership, access, replacement, geometry, atomic publication, interruption, retries, concurrency, clear and SVG safety.
- 13 physical-iPad application checks passed for editable restoration, page isolation, crop/rotation geometry, portrait/landscape/zoom alignment, clear, input hit-testing in markup/read modes and unchanged original bytes. These are application-owned checks with synthetic strokes; physical Apple Pencil gestures are not covered.
- Actual iPad PencilKit output versus SVG rasterization: approximately 97.46% ink intersection-over-union at the recorded threshold. All six sampled widths matched; the erased band had zero residual ink in both outputs.
- Browser acceptance used the real PDF.js viewer and API contract in a loopback-only fixture server. SVG revision display, hide/show, scale, rotation, original text selection and clearing to revision 2 passed, without page errors.

Issue #2's complete physical Apple Pencil user story remains to be exercised by the user. The original isolated acceptance did not write real-user annotations. The later requested real-document walkthrough is recorded below.

## Deployment and rollback

The existing pinned CWA image is retained. Compose adds read-only bindings for the API/store, registration, PDF template and SVG overlay module. Runtime annotation data stays in the existing /config mount. The deployment backs up the previous service Compose file and app database under the user's Backup directory. To roll back, restore the saved service Compose file and recreate only calibre-web-automated using the Homelab maintenance entry point; retain the annotation SQLite file for recovery. No whole-stack restart, image update, PDF modification or library migration is required.

Live deployment verification: the pinned-image service is healthy; anonymous annotation access returns 401. The installed iPad connected with its saved account and passed seven live checks, including session/CSRF transport, file identity and rejection of an impossible file version. That initial live check kept the revision count at zero. The later explicitly requested real-document walkthrough below created and cleared test revisions.


## Real document walkthrough (2026-12-01)

The installed build used the saved iPad account to download and read Calibre book 138, *The C Programming Language, Second Edition* (251 pages). Programmatic PencilKit strokes were placed through the actual reader's overlay, published to the deployed API, erased and cleared through new revisions. The original PDF SHA-256 and selectable page text stayed unchanged. Only test strokes on previously untouched pages were created; their latest revisions are blank, and history is retained.

This walkthrough found and fixed two issues missed by isolated fixtures: `/show/<id>/pdf` returns inline PDF content (the client must allow it while still rejecting HTML/JSON and non-PDF MIME types), and PDFKit can reposition the page controller after the overlay is created (canvas geometry must be recomputed after reader layout). The complete navigation-bar reader now has a device regression check, in addition to crop/rotation/zoom checks.

The browser was signed out. Web acceptance used the deployed reader HTML/static assets and exact authenticated API responses obtained by the iPad, replayed read-only on loopback; no account password or session cookie left the device. Two strokes, erasure, blank revision, hide/show and zoom were visibly checked. This does not claim an authenticated desktop-browser production session or physical Apple Pencil handwriting.

An opt-in Debug `--live-annotation-experience` flag repeats the real-document walkthrough, uses separate local storage, and pauses at each stage for browser inspection. It writes test annotations to the signed-in account on an untouched page of book 138. Normal launch never runs it.

## Build 13 touch crash fix

A real Build 12 iPad crash (`LibraryPad-2026-12-01-210536.ips`) showed an unrecognized selector in `ReadingPDFView.gestureRecognizer(_:shouldReceive:)`. The subclass intercepted PDFKit gestures and called an optional delegate method on `PDFView` that was not implemented. Reader chrome taps now use a dedicated `UIGestureRecognizerDelegate` instance; PDFKit keeps its inherited touch behavior. The device regression verifies the subclass does not override that selector. `--ui-pen-touch-check` optionally holds the isolated reader fixture open for 60 seconds for actual touch acceptance before continuing the reading regression.

On the connected iPad, the reported 880-page *Transactional Information Systems* was opened through its detail-page Pencil entry. Entering annotation mode twice, touching/dragging the page and returning to reading stayed alive in Build 13. This verifies UI touch handling; physical Apple Pencil strokes were not exercised.
