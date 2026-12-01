# Cloud conversion and desktop annotations

Build 9 adds book-detail **Read and annotate** and **Convert format**, plus **Account → Cloud conversions**. An EPUB-only book must finish server-side EPUB → PDF conversion before PencilKit opens. The original EPUB remains available; PDF is listed first and becomes the preferred reading format for that account/book. This is a reading preference, not replacement of Calibre's source files or a global metadata field.

The conversion sheet shows supported source/target formats, own jobs and progress, and aggregate queued/running conversion counts. Other users' book titles and jobs are not disclosed. Closing the sheet keeps the server job running. Pending request IDs are saved by server/account/book/source/target so uncertain replies can be retried without duplicating work. Failed jobs can be resubmitted. Polling runs only while the sheet is visible.

## Server contract

- GET `/api/mobile/v1/books/<id>/conversion`: actual formats, supported sources/targets, edit permission/converter availability, preferred format.
- POST `/api/mobile/v1/books/<id>/conversions`: `request_id` UUID, uppercase `source`/`target`, `make_primary` boolean; returns an asynchronous job. Existing targets are reused and never overwritten.
- GET `/api/mobile/v1/conversions`: own accessible jobs and aggregate conversion queue counts.
- GET `/api/mobile/v1/conversions/<uuid>`: one own job with current library access rechecked.

Uses the normal authenticated viewer session; conversion additionally requires edit permission and CSRF. Per-user/book UUID preferences and idempotency records live in `/config/mobile-conversions-v1.sqlite`. The existing serial Calibre worker performs conversion. Unfinished jobs become failed after a server restart and can be retried explicitly. Five active jobs per account are allowed. Google Drive libraries are currently unsupported. Conversion success verifies the source digest and validates nonempty, unencrypted PDF output before publishing the PDF preference.

Deployment binds `cps/mobile_conversions.py` read-only alongside `cps/main.py` in the existing CWA Compose service. No image upgrade or other service restart is required.

## Desktop annotation stream

Right-click a PDF.js page to add a text note. Select text within one page, then right-click to highlight or underline it. **Page notes** shows the stored text and allows deleting desktop objects. Annotations are separate SVG image layers; original PDF bytes are unchanged. Browser UI follows Chinese/English navigator language, while LibraryPad uses system bundle language selection.

`.../pdf/<sha256>/web-pages`, `.../web-pages/<page>` GET/PUT and `.../web-pages/<page>/svg?revision=<n>` use the same ownership, current-PDF hash and page-geometry checks as PencilKit. Desktop revisions have independent CAS/idempotency streams in the existing annotation database. The server generates SVG from bounded structured rectangles/notes; it never accepts arbitrary desktop SVG or HTML. Note text uses DOM textContent. PencilKit archives and their revisions are never replaced by web objects.

LibraryPad **Sync** fetches desktop objects into a separate cached layer. Highlights, underlines and note markers appear above the PDF, and **Reading settings → Desktop annotations** shows their text. Cached objects remain readable offline. Desktop objects are edited/deleted in Web; the PencilKit eraser edits hand-drawn ink.

## Verified evidence

2026-12-01: 49 Swift tests, 29 isolated backend tests and 12 rotation/zoom coordinate roundtrips passed. Physical iPad submitted and replayed a real EPUB conversion for book 171 (Pride and Prejudice), producing a 418-page PDF with preferred PDF state. Original EPUB SHA-256 and book 138's annotated original PDF SHA-256 remained unchanged; its page 26 PencilKit head remained revision 4. Desktop right-click note/highlight/underline, refresh persistence and deletion were exercised in the actual PDF.js viewer against an isolated loopback API. Live authenticated desktop-object publication, idempotent replay and restoration were checked using the iPad's existing session; no credentials were exported. Physical Pencil/finger gestures and a signed-in desktop browser against production were not exercised.
