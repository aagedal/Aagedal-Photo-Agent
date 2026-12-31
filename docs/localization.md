# Localization

The app ships in English (source and fallback), Norwegian Bokmål (`nb`), German (`de`),
French (`fr`), Spanish (`es`) and Simplified Chinese (`zh-Hans`).

- `Aagedal Photo Agent/Resources/Localizable.xcstrings`: all UI strings. Keys are the English text.
- `Aagedal Photo Agent/Resources/InfoPlist.xcstrings`: the permission prompts from Info.plist.
- Settings › General › Language (`Views/Settings/AppLanguageSettings.swift`) writes this
  app's `AppleLanguages` override. "System Default" removes the override, and the app then
  follows macOS, including the per-app choice in System Settings.
- UI language only. Metadata written to photos, keyword lists, Person Names, saved names
  that code looks up (presets, the "New Mission" placeholder), and file and folder names
  stay in English or in the user's data language. Persisted English values are translated
  where they are displayed (for example `IPTCMetadata.localizedFieldName`,
  `VariableProvenanceHistoryEntry.localizedReason` and `KeyboardShortcutPreset.localizedTitle`).

## Writing localizable code

See [localization-code-guide.md](localization-code-guide.md). In short:

- A literal passed straight to a SwiftUI initializer (`Text("…")`, `Button("…")`, `.help("…")`)
  is extracted automatically.
- Any other user-visible `String` must use `String(localized: "…")`. That covers `displayName`
  properties, errors, status messages, NSAlert and NSPanel text, and literals passed to
  helpers that take `String`.
- Write a whole sentence for each plural variant. Never build a sentence from fragments.
- Never localize persisted values, rawValues, logs, MCP protocol text or AI prompts.

## Adding or updating translations

1. Build into a known DerivedData folder:
   `xcodebuild build -scheme "Aagedal Photo Agent" -derivedDataPath /tmp/dd-l10n CODE_SIGNING_ALLOWED=NO`
2. Sync new keys into the catalog, which also removes stale ones:
   `python3 scripts/l10n/sync_catalog.py "Aagedal Photo Agent/Resources/Localizable.xcstrings" /tmp/dd-l10n`
3. Export untranslated keys in chunks:
   `python3 scripts/l10n/split_for_translation.py "Aagedal Photo Agent/Resources/Localizable.xcstrings" /tmp/tr 400 --only-missing`
4. Translate each `chunkNNN.json` into `chunkNNN.out.json`, an object of
   `{key: {nb, de, fr, es, zh-Hans}}`. Follow
   [localization-translation-guide.md](localization-translation-guide.md) for tone and
   the glossary; German uses "du". Check each chunk with
   `python3 scripts/l10n/validate_chunk.py /tmp/tr/chunkNNN.json`.
5. Merge the chunks:
   `python3 scripts/l10n/merge_translations.py "Aagedal Photo Agent/Resources/Localizable.xcstrings" /tmp/tr`
   The merge rejects any translation whose format specifiers differ from the key.
6. `LocalizationCatalogTests` fails if any key is untranslated or a specifier doesn't match.

To add a language, add its code to `knownRegions` in the project, to `AppLanguage`, to the
`LANGS` lists in the scripts, and to `LocalizationCatalogTests.shippedLanguages`.
