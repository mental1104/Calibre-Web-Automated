# System-language localization

The app supports English, Simplified Chinese and Traditional Chinese. It uses the OS's bundle language selection; unsupported languages fall back to English. Normal launch does not set AppleLanguages, AppleLocale or a custom app language preference. The app's display name is localized as Library / 书库 / 書庫.

One set of Localizable.strings and InfoPlist.strings sources lives under Sources/LibraryConnection/Resources/{en,zh-Hans,zh-Hant}.lproj. SwiftPM processes the resources for LibraryConnection, while the app target references the same files in its Resources build phase. Both the main app and the package therefore declare the supported languages. App-target registration is required: a localized dependency alone does not make the containing app advertise those languages.

L10n.text resolves UI/status/error keys from Bundle.module; L10n.format handles typed placeholders. Books and search matches choose singular/plural English keys; Chinese uses the appropriate counter. Library data, book titles/authors, original PDF text, embedded outline labels, shelf names and custom bookmark titles are not translated. Generated bookmark labels are localized at display time. An optional automaticTitle field preserves compatibility with existing bookmark archives; legacy Page N defaults are recognized, and renaming explicitly preserves the user's text.

Coverage includes login and credentials warnings, library/shelves and details, offline/iCloud messages, PDF reading/settings/navigation, search counts, accessibility labels, PencilKit states/conflicts, and client errors. Product names, identifiers, network fields and original document content remain unchanged.

LocalizationTests verify key parity, non-empty translations, format-placeholder parity, source-key coverage, system language matching, English fallback, count grammar and backward-compatible bookmark titles. Existing UI tests explicitly launch in English so their accessibility text assertions are independent of the Mac/iPad system language.

Debug --ui-localization-preview with --ui-library-fixture renders the actual login, PDF reader and search panel using isolated local preferences and no server writes. Per-process -AppleLanguages and -AppleLocale arguments exercise each language; they do not modify the device's system settings. Pass app arguments after devicectl's -- separator. Reports/screenshots are written to Caches/localization-check/<language>.

Build 8 verification: 173 keys in all three languages; 47 Swift tests, 30 per-language device checks, all 61 prior functional checks and 7 live service checks passed. Chinese/English/traditional login, PDF reading and search screens were rendered and captured on the physical iPad. UI-test sources typechecked. Language overrides were confined to test processes; final launch used the device's actual language preferences.

Build 9 extends the shared tables to 195 keys, adding cloud conversion, queue, Pencil gating and desktop annotation labels. Source coverage and placeholder parity remain tested.

Build 10 adds EPUB reader/highlight actions and messages (201 shared native keys). The shared EPUB selection toolbar independently follows the same Chinese/English choice in Web and iPad.

Build 11 has 213 shared native keys and adds the reading-mode chooser, horizontal page labels, font controls and paging errors. Vertical reader resources are unchanged; horizontal controls follow the same system language.
