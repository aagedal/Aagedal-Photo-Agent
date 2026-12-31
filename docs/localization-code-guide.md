# Localization conversion guide (Aagedal Photo Agent 3.0)

Goal: every user-visible string in the macOS app must be localizable through the
String Catalog `Aagedal Photo Agent/Resources/Localizable.xcstrings` (English is the
source language and the key; translations to nb, de, fr, es, zh-Hans are added with the scripts in scripts/l10n).

Project facts: Swift 6, MainActor default isolation, macOS 26 deployment target,
`SWIFT_EMIT_LOC_STRINGS = YES`. The compiler extracts a string into the catalog only
when the literal is typed as `LocalizedStringKey`, `LocalizedStringResource`, or is
the literal argument of `String(localized:)` / `AttributedString(localized:)`.

## Already fine — leave alone
- SwiftUI literals: `Text("Foo")`, `Button("Foo")`, `Label("Foo", systemImage:)`,
  `Toggle("Foo", …)`, `Picker("Foo", …)`, `Section("Foo")`, `.help("Foo")`,
  `.accessibilityLabel("Foo")`, `TextField("Foo", …)`, `.navigationTitle("Foo")`,
  `.alert("Foo", …)`, `.confirmationDialog("Foo", …)`, `Menu("Foo")`,
  `CommandMenu("Foo")`, `Text("\(n) photos")` (interpolation is fine).
- `Text(verbatim:)`.
- `String(localized: "…")` already present.

## NOT extracted — these must be fixed
1. Properties/functions returning user-facing `String`: `displayName`, `title`,
   `label`, `shortLabel`, `helpText`, `subtitle`, `summary`, `description` shown in UI,
   `errorDescription` / `failureReason` / `recoverySuggestion` (LocalizedError),
   status/progress messages (`statusMessage = "Exported 3 photos"`), toast/banner text,
   empty-state text built in view models.
   → wrap each literal: `return String(localized: "Internal Editor")`.
   Interpolation works: `String(localized: "Exported \(count) photos")`.
2. AppKit: `NSAlert.messageText/informativeText`, `addButton(withTitle:)`,
   `NSSavePanel/NSOpenPanel .message/.prompt/.title/.nameFieldLabel`,
   `NSMenuItem(title:…)`, `NSWindow.title`, `NSToolbarItem.label`, tooltips →
   `String(localized: "…")`.
3. Literals passed to custom views/functions whose parameter is `String`
   (e.g. `SettingsRow(title: "Output folder")`, `makeButton("Save")`,
   `sectionHeader("Caption")`). SwiftUI shows a `String` verbatim, so these are NOT
   localized. Fix at the call site: `SettingsRow(title: String(localized: "Output folder"))`.
   Alternatively, if (and only if) the helper is private/fileprivate or every caller is in
   YOUR file list, you may change the parameter to `LocalizedStringKey` (or
   `LocalizedStringResource`) and pass it to `Text(...)` — but never change the signature
   of a type or function that is used from files outside your list (another agent owns
   those files and is editing them in parallel). Check with grep before changing.
4. `Text(someString)`, `Button(someString)`, `Label(someString, systemImage:)`,
   `.help(someString)` etc. where `someString` is a `String` built from literals
   (ternaries `cond ? "On" : "Off"`, `switch` results, `"Foo" + x`, string arrays of
   labels, dictionaries of labels). Make the source localized
   (`cond ? String(localized: "On") : String(localized: "Off")`), or type the
   variable as `LocalizedStringKey`.
5. Enum `rawValue` shown in UI (`Text(tab.rawValue)`, `Picker` rows using rawValue):
   rawValue is usually persisted, so NEVER change rawValue. Add (or reuse) a
   `displayName: String` computed property returning `String(localized: …)` and show
   that instead.
6. Strings concatenated from fragments (`"Exported " + "\(n)" + " photos"`, or
   `"\(n) photo" + (n == 1 ? "" : "s")`) → make one full sentence per variant:
   `n == 1 ? String(localized: "Exported 1 photo") : String(localized: "Exported \(n) photos")`.
   Translators need whole sentences. Keep word order inside one localized string.
7. Static/global lets of label arrays (`let columns = ["Name", "Date"]`) → localize
   each element.

## Do NOT localize (leave English)
- Anything persisted or interchanged: UserDefaults keys, enum rawValues, JSON/XMP/IPTC
  field names and values written to files, file names, template variable tokens
  (`{city}`), keyword/Person-Names data, category names that are data (see
  "data-language" note below), notification names, identifiers, URL strings,
  SF Symbol names, CSV/export headers that other software parses, AppleScript/MCP.
- Logging: `Logger`, `os_log`, `print`, `debugPrint`, `assertionFailure`, `fatalError`,
  `precondition` messages, diagnostic log text, crash/debug dumps.
- Everything in `Services/Automation/MCP*` and other MCP-helper protocol text: tool
  names, tool descriptions, JSON schema text, and error messages returned to the MCP
  client (they are read by an AI agent, not shown in the app UI). If a string is shown
  in the app UI as well, localize only the UI usage.
- Prompts and instructions sent to an AI/LLM model (DescriptionAssistant prompts etc.)
  — they stay English. But UI labels around those features ARE localized.
- Test files. Developer-only debug menus may be skipped.
- Strings compared against later (`if label == "Keywords"`) — check every usage of
  a string before localizing it. If code matches on displayed text, refactor to match
  on the enum/case instead, or leave it and note it in your report.
- Data-language vs UI-language: values that become metadata in photos (IPTC
  defaults, category names written into the Person Names text file, sport names
  used as data) follow data, not the UI locale. Only localize the UI label.
- Proper nouns / brand names / format names stay as literal inside the sentence:
  "Photo Mechanic", "Camera Raw", "Lightroom", "IPTC", "XMP", "JPEG", "HEIC", "FTP",
  "C2PA", "GPS", "EXIF".

## Comments for translators
When a short string is ambiguous ("Label" = colour label? "Clear" = verb?), add a
comment: `String(localized: "Clear", comment: "Button: removes the value")`.
For SwiftUI literals: `Text("Clear", comment: "…")`. Don't over-do it; only for
genuinely ambiguous 1–2 word strings.

## Formatting
- Numbers in sentences via interpolation (`\(count)`) — the catalog gets `%lld`.
- Don't interpolate pre-formatted English pieces like `"\(n) photo\(n == 1 ? "" : "s")"`
  inside a localized string; split into variants as in rule 6.
- Dates/numbers: use `formatted()` / formatters with the current locale, not fixed
  English month names.

## Swift gotchas
- `String(localized:)` is fine in `nonisolated` and `Sendable` contexts.
- In a `switch` returning String, wrap each `return "…"` literal.
- Inside `LocalizedError.errorDescription` that interpolates an underlying
  `error.localizedDescription`, that's fine: `String(localized: "Could not save: \(error.localizedDescription)")`.
- `Text(String(localized: "…"))` is pointless — if the literal is directly in a SwiftUI
  initializer it is already extracted.
- `ContentView.swift` has a huge modifier chain at the type-checker limit — keep edits
  there minimal and don't add complex expressions inline in the `base` chain.
- Avoid ambiguity: `Button(String(localized: "x")) {}` is fine; passing
  `LocalizedStringKey(variable)` is WRONG for runtime data (it would look it up as a key).
- Tests in the test target compare English strings; English output must stay
  byte-identical (keys are the English text). Do not reword English text.

## Workflow
See docs/localization.md for building, syncing the catalog and translating new keys.
