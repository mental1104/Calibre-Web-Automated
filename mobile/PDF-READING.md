# Mobile PDF reading

The reader defaults to continuous vertical scrolling and fit width. Reading settings switch to horizontal swipe pages or fit page. Tap the page count to enter a valid physical page number; the settings menu offers the same action. Hide controls expands the reading area; tap the page to show them again. Single-tap chrome gestures are disabled in handwriting mode, wait for native double-tap zoom, and avoid PDF links and active text selections.

Reading position and layout/fit choices are saved locally. The identity is a digest of server, username, book UUID and original PDF SHA-256; a renamed/redownloaded identical PDF retains its position, and a replaced PDF has separate progress. Local documents without an account use their file digest. No password, cookie or temporary download path is stored in the progress key. Invalid, obsolete-schema or out-of-range saved locations are ignored.

Progress records a normalized viewport-center anchor in crop-box PDF coordinates. The reader samples changes while visible, persists on close/background/teardown, and deduplicates unchanged writes. Mode changes and viewport resizing refit the selected sizing mode and restore the anchor after PDFKit finishes repositioning its pages. The visible point can clamp near document boundaries or when a whole page fits. Resizing refits the page; custom pinch zoom is not retained across a viewport resize. Rotated page dimensions are included in fit calculations. Handwriting geometry is recomputed after layout.

PencilKit archive-byte changes after decoding do not represent edits. Local commits and canvas updates compare PKDrawing equality, so opening/restoring an unchanged drawing does not create a pending mutation or a spurious conflict with a newer server revision.

## Verification

Connection tests include durable store recreation, identity separation, replacement/out-of-range progress, invalid/future records and page-entry validation. Debug device checks exercise the complete SwiftUI reader using the real multi-page textbook cached by the earlier walkthrough, with isolated preferences and local annotation storage; they do not change the signed-in user's server annotations. They cover fit width/page, continuous/swipe modes, page jumps, immersion, viewport anchor preservation, reopen/renamed download, rotated crop boxes, text access and original-file digest. Rotation checks resize the real PDFView through portrait/landscape dimensions; physical rotation, finger gestures and Apple Pencil touch are separate manual checks.

Run the device harness with `--ui-library-fixture --ui-remember-login --ui-device-check --ui-reading-check --ui-annotation-check --ui-pdf-reader-check`. Checks run in an independent task because presenting a full-screen reader cancels the underlying SwiftUI view task. Reports/screenshots are written to the app's Caches/reading-check directory, and combined boolean results to Caches/library-device-check.json.

This phase adds local reading progress. Cross-device progress synchronization, OCR, margin trimming and annotation auto-sync are not included. Document search, outlines and bookmarks are described below. Annotation publication continues to use explicit Sync; Web uses Refresh handwriting.

For the user's Web acceptance, book 138 (*The C Programming Language, Second Edition*), physical page 26, revision 4 contains one red stroke and one blue circle. These two test marks were deliberately retained at the user's request. The reading harness must not clear or overwrite them.

Verified on build 6: 40 Swift tests, 40 app-owned physical-iPad checks (16 reading, 15 handwriting and 9 original reader checks), and 7 live service checks passed. The installed app was returned to normal launch. UI test sources were adapted to the new settings and page-jump controls; full XCTest gesture execution was not performed in this run.

## Document navigation (build 7)

The toolbar's contents button opens one panel with Contents, Pages, Bookmarks and Search. Embedded PDF outlines preserve hierarchy and page destinations; documents without an outline offer page thumbnails instead. Thumbnails are generated lazily from a separate PDF instance on a serial actor, with a 48-entry / 24 MiB cache. The current page is highlighted in the grid.

Bookmarks save the viewport anchor and an editable title, one bookmark per page. Add/remove is available from reading settings and the Bookmarks panel; rename uses the bookmark's context menu. They are stored locally under `pdf.bookmarks.v1.<same account/book/file digest as reading progress>`, separately from progress, and survive reopening an identical download. Replaced PDFs and other accounts use separate bookmarks. No bookmark metadata is written into the source PDF or annotation service.

Search uses PDFKit's asynchronous text search on a separate document instance for each query. New queries cancel prior sessions; session identity prevents late callbacks from filling newer results. Results show page numbers and surrounding text, with a 500-result cap and a refine-query message. Selecting a result maps character ranges back to the reader's own PDF instance for temporary highlighting. Clearing the query removes results; leaving the search tab/panel cancels unfinished work. Scanned pages without a text layer are not OCR-searched.

Explicit jumps from outlines, thumbnails, search, bookmarks, page entry and native PDF destination links retain a bounded 32-position return trail. The reader footer offers Back to page, restoring the prior viewport anchor. Passive scrolling does not fill this trail; it is not persisted across closing the reader. Temporary search highlights clear when returning or making another navigation jump. These highlights do not change the PDF or PencilKit data.

The navigation device harness uses the real 251-page textbook, its 16 embedded outline rows and isolated local bookmark/progress preferences. It checks chapter navigation and return, thumbnails, bookmark creation/rename/reload/removal, text hits, highlights, search cancellation/result limits, empty queries, native-link return, absent outlines and unchanged source bytes. Add `--ui-navigation-check` to the previous device flags to include these checks. Screenshots/reports are written to Caches/navigation-check. Physical finger and Pencil gestures remain separate manual acceptance.

Verified on build 7: 43 Swift tests, 61 app-owned physical-iPad checks (21 navigation plus all 40 prior reading/handwriting/reader checks), and 7 live service checks passed. PDFKit returned 199 matches for printf, matching an independent pypdf extraction count. Book 138 page 26 still contains the two requested test strokes at revision 4; the production PDF SHA-256 remains unchanged.
