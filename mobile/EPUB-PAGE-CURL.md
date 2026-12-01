# EPUB vertical scrolling and horizontal paper pages

Build 11 keeps **Vertical scroll** and adds **Horizontal page turn** in the reader's top-left Reading mode menu. The default remains vertical. The chosen mode and the horizontal font size are saved locally. This change applies to the iPad EPUB reader; the Web reader and PDF rendering are unchanged.

## Scope

Vertical scrolling still loads the existing `Resources/EPUBReader/index.html`, with its continuous chapter layout, original font controls and persistent highlight palette. That entry file is byte-identical to build 10. The native mode chooser is available in both modes.

Horizontal reading loads a separate `paper.html`: paginated EPUB.js layout, one page at a time, warm paper colors, serif text and increased line spacing. The page has a maximum width of 820 points with centered gutters in a wide window. Font controls, highlights, mode switching and Done live in native chrome; a page tap toggles the horizontal reader's chrome. The footer counts pages within the current chapter, since whole-book page counts change with font and viewport size. Wide screens remain single-page in this version.

## Native curl and selectable text

`EPUBPageCurlHost` uses UIKit UIPageViewController with `.pageCurl` and a synchronous adjacent-page data source. The current page remains a live WKWebView, including native text selection. The two adjacent pages have on-demand WKWebView snapshots for UIKit's page bending, reverse face and shadows. A completed turn restores the live EPUB view at the target CFI. Pages are never converted to PDF or permanently rasterized.

The host prepares snapshots in memory using the same engine, while covering the live view and suspending intermediate reading-position writes. It retains only the current page and its immediate neighbors. Turning is enabled after these neighbors are ready, so empty or wrong pages are not supplied to UIKit. Reflow uses the current CFI, then rebuilds the neighboring images. Font/viewport changes and new highlights invalidate these images. Closing the reader cancels pending rendering work.

Long-press selection and the highlight list pause page-turn gestures. The compact palette appears for a selection or an opened highlight list in horizontal mode; the vertical palette retains its previous behavior. Returning to reading re-enables the native pan gesture after any affected page images have refreshed. Independent EPUB highlight persistence/sync stays as described in EPUB-HIGHLIGHTS.md.

## Validation

The opt-in DEBUG `--live-epub-curl-check` downloads book 171 with the iPad's existing session, then uses an isolated offline annotation identity and isolated preferences. It verifies vertical layout, mode switching, UIKit curl configuration, prepared neighbors, live text selection, forward/back CFIs, font reflow, selection/gesture arbitration, highlight persistence, compact/wide viewports, immersive controls, preference restoration and return to the vertical entry point. App-owned screenshots sample the native transition, but UIKit's compositor curl surface is not fully included by drawHierarchy. The curved edge, reverse face and shadow were separately confirmed on the real iPad through Device Hub with a temporary slow-animation DEBUG preview; the preview code was removed before delivery. No production annotations or original EPUB bytes are changed by this check.

The check creates text ranges and starts native transitions programmatically. Physical finger dragging, drag cancellation and selection-handle ergonomics still require manual acceptance. Compact viewport coverage uses an iPad form sheet and a full-screen window; it does not claim physical device rotation. The existing PDF/device and vertical EPUB highlight checks are run separately as regressions.

Build 11 acceptance: 20 app-owned paper-mode checks and 57 Swift tests passed. The measured forward curl plus adjacent-page preparation was about 1.07 seconds on the connected iPad Pro. The original EPUB file hash stayed unchanged, and the vertical entry file was compared byte-for-byte with build 10.
