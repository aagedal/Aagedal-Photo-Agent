# Linking Person Names, Known People and Teams

Status: proposal, 2026-12-30.

## Progress

- [x] Phase 0 — Move to Category… in the editor (2026-12-30). Model logic and tests in
  `EditableStructuredKeyword` (`canMove(into:)`, `move(into:)`, `moveDestinations(for:)`,
  `EditableStructuredKeywordMoveTests`); picker sheet `MoveToCategorySheet` in
  `StructuredKeywordEditor.swift`. Drag-and-drop now uses the same model logic. Not yet
  tried in the running app.
- [x] Phase 1 — Resolver, link notes, statuses, file watcher (2026-12-30).
  `PersonNamesLinkResolver` + `PersonNamesLinkResolverTests` (rules 1–5, suggestions,
  team-category preference, Unicode/case); `KnownPerson.personNamesLink` note, saved quietly
  (without touching `updatedAt`) when a link is confirmed by name, saved as a real edit when
  the user picks an entry; `PersonNamesLinks` (shared, cached per list version). UI: status
  line under each name in Known People, a "Person Names" section in the person sidebar
  (Show in Person Names, Change…/Choose Entry…, Did you mean…, Add to Person Names…), and
  name badges plus a "not in Person Names" count in the team editor. Local-mode watcher:
  `KeywordListsLocalFileWatcher` (FSEvents on the Lists folder, ignores the app's own
  writes, turned on and off by `KeywordListsCloudCoordinator.refresh()`). Not yet tried in
  the running app.
- [ ] Phase 2 — Full-entry apply for faces and jersey numbers
- [x] Phase 3 — Team import and category language (2026-12-30), done ahead of Phase 2
  because the team editor showed missing names with no way to add them.
  `PersonNamesTeamImport` (pure: members, proposed destination, row states, apply) +
  `PersonNamesTeamImportTests`; `PersonNamesCategoryVocabulary` (top level and sport names in
  en/nb/sv/es/fr/zh/ko, detection); "New categories in" setting (Automatic or a language) in
  the Person Names pane and the preview sheet; remembered category per sport in app settings.
  Entry points: "Add to Person Names…" in the roster, and clicking a missing or ambiguous
  name's badge (opens the preview with just that person ticked). Not yet done: offering it
  right after a team sheet import. Not yet tried in the running app.
- [ ] Phase 4 — Renames
- [ ] Phase 5 — Role move and removal

## In one paragraph

Person Names (the tab-indented `personShown.txt`) stays a plain text file and stays the only
place where names, synonyms, titles, related keywords and categories live. Known People
(faces) and Teams (jersey numbers) keep their own JSON files. They connect to Person Names
**by name**, using the same name-and-synonym lookup that tagging already uses. No IDs are
written into the text file. Once that connection is reliable, a Known Person's separate
*role* field can go, because the `@title` in Person Names already does that job.

## Ground rules

1. **The text file stays simple.** The syntax doesn't change: tabs for nesting, `[Category]`,
   `{synonym}`, `@title`, `#keyword`. A person, Photo Mechanic or an AI model can edit it
   without knowing about faces or teams.
2. **No IDs in the text file.** Links are worked out from names when the file is read.
   Anything extra that a link needs is stored on the Known People or Teams side, in their
   JSON.
3. **One owner for each piece of information** (table below). Nothing is copied between
   stores and kept in sync.
4. **Edits from outside the app are normal, not an error.** If a name moves, is renamed or
   disappears in the text file, the app shows what no longer matches and offers to fix it.
   It never "corrects" the text file on its own.

## Who owns what

| Information | Owner | Stored in |
|---|---|---|
| Name as written in photos, synonyms | Person Names | `structured/personShown.txt` |
| Title / role (`@title`) | Person Names | same file |
| Related keywords (`#keyword`) | Person Names | same file |
| Category path (Sport › Fotball › Brann) | Person Names | same file |
| Face embeddings, thumbnail, notes | Known People | `KnownPeople/people/<uuid>.json` |
| Jersey number, kit colours, staff list | Teams | `teams/<uuid>.json` |
| Player ↔ face | Teams | `RosterPlayer.knownPersonID` (already exists) |
| Face ↔ Person Names entry | worked out by name, category as tiebreaker | a short link note (name + category last found) in the Known Person JSON |

Today the Known Person `role` field overlaps with `@title`. This plan removes that overlap
(Phase 5).

## How things work today

Findings from reading the code. These are the starting point.

- **Titles are already looked up by name.** Caption variables get a person's title from
  `StructuredKeywordService.personShown.allTitlesByNormalizedName()`, keyed on the name in
  Person Shown. So a name-based link already exists for `@title`. This plan makes it explicit
  and extends it.
- **Face and jersey writes only write the bare name.** `FaceRecognitionViewModel`
  (`applyNameToMetadata` / `applyAllNamesToMetadata`) adds the group name or the confirmed player name to
  Person Shown and nothing else. Picking the same name from the Person Names picker
  (`MetadataPanel.addStructuredPeople`) also writes the synonyms and adds the `#keywords`
  (plus the categories, when "Add category names as keywords" is on) to Keywords, checked
  against the approved list. So naming a face gives a poorer result than picking the name
  by hand. Fixing this is the most useful single piece of the plan.
- **Teams already link to Known People by UUID** (`RosterPlayer.knownPersonID`). Staff
  (`TeamStaffMember`) have a name and a role but no link.
- **Face naming already autocompletes from Person Names** (`FaceGroupCardView`,
  `FaceGroupDetailView` use `personShown.allSearchableNames()`).
- **A name used twice resolves to the first one in tree order** (`activation(forName:)`). The
  picker can already tell such names apart ("Ole Olsen — Brann"), but lookups by name alone
  can't.
- **Every save rewrites the whole file** (`saveTree` → `StructuredKeywordSerializer`). Blank
  lines and space indentation from hand edits are normalised on the first save in the app.
  That's already true today, and it's fine as long as it's documented.
- **Outside edits showed up live only with iCloud on.** iCloud mode uses `NSMetadataQuery`. In
  local mode there was no file watcher, so an edit made by an AI or a text editor wasn't seen
  until something reloaded the list. *(Fixed in Phase 1, see File handling.)*

## How a link is worked out

### Faces are told apart by the face, not the name

Face recognition never uses names. A face is matched to a Known Person by its embedding, and
each Known Person has its own UUID. Two people called Ole Olsen are two Known People with two
sets of face samples, and recognition keeps them apart whatever they're called.

Names matter in only two places:

- linking a Known Person to a Person Names entry (this section), and
- what gets written into the photo. Person Shown is plain text, so two Ole Olsens look the
  same in a photo. The `@title` in the caption is what tells readers apart.

### Remember where the person was found last time

Neither of the simple keys works on its own:

- **Name alone** can't tell two Ole Olsens apart, and breaks when someone changes their name.
- **Category + name** handles namesakes, but breaks when someone moves: the politician who
  leaves politics, the player who changes clubs.

So the link uses both: the name first, and the category as a tiebreaker and as the place to
look for suggestions. Each Known Person keeps a short note in its own JSON (never in the text
file):

```json
"personNamesLink": {
  "name": "Kari Nordmann",
  "path": ["Politikk", "Arbeiderpartiet"],
  "nameWasShared": false
}
```

- `name`: the entry name it matched last time.
- `path`: the categories above that entry.
- `nameWasShared`: whether another entry had the same name when the link was last confirmed.

The note is set when you pick an entry, and updated quietly when a link resolves with
certainty. It's only written when something actually changed, so a Person Names reload doesn't
cause iCloud traffic for every Known Person.

### The rules, in order

Names are compared ignoring case and Unicode normalisation (the existing `canonicalKey`).

1. **Same name, same place** → linked.
2. **Same name, found in one place only, but not the remembered one** → the entry has moved.
   - If the name wasn't shared last time, follow it quietly and update the note.
   - If it was shared (there were two Ole Olsens, now there's one), **ask**: the one that's
     left may be the other person.
3. **Same name, found in several places** → use the remembered place. If none of them is the
   remembered place, or nothing is remembered yet, the link is **ambiguous**: ask once, then
   remember the answer.
4. **Name found only as a `{synonym}`** → linked. Known People shows "Now called Kari Hansen
   in Person Names. Rename?" It always asks and never renames on its own.
5. **Not found at all** → **not in Person Names**, with three actions:
   - **Add to Person Names…**, with the remembered category prefilled.
   - **Did you mean…**: up to three entries, ranked by being in the remembered category,
     similar spelling (ignoring accents, so Ødegaard matches Odegaard), sharing the first
     name or surname, and having the same `@title`. Picking one relinks the person and asks
     whether to rename the Known Person to match.
   - **Choose entry…**: a full, searchable picker.

**Roster players and staff:** if a player is linked to a Known Person, they use that person's
link. Otherwise the name is looked up with a preference for the team's own category, so an
entry under `Brann` beats the same name elsewhere. Teams don't get their own note.

### Examples

- **Two Ole Olsens**, one in `Sport › Fotball › Brann` and one in `Politikk › Høyre`. Each
  Known Person remembers its own place. When you name a face, the autocomplete already shows
  "Ole Olsen — Brann" and "Ole Olsen — Høyre", and your choice is remembered.
- **A new namesake turns up**: a second Kari Nordmann is added under Sport. Rule 3: the
  remembered place (Politikk) wins, so nothing needs asking.
- **Marriage, renamed in the app**: Kari Nordmann becomes Kari Hansen in the Person Names
  editor, and the old name is kept as a synonym (the default). The Known Person still
  resolves (rule 4), and the rename sheet asks whether to rename the Known Person too. Photos
  already tagged keep "Kari Nordmann", which is right for when they were taken.
- **Marriage, renamed by an AI that dropped the old name**: rule 5. "Kari Hansen" comes first
  among the suggestions, because she's in the remembered category, shares the first name and
  has the same title.
- **Politician leaves politics** and is moved to `[Tidligere politikere]`: rule 2. The name
  wasn't shared, so the link follows quietly.

### What you see

- **Known People** (list and the edit sidebar): a small line under the name, for example
  *Sport › Fotball › Brann · Spiss*, taken from Person Names, with "Edit in Person Names"
  (reusing the existing `.show(name:)` jump into Settings). People who need attention show a
  quiet tag ("Not in Person Names", "Which Ole Olsen?", "Moved?") with the actions above.
- **Team editor**: the same tag on each player and staff row, plus a count in the header
  ("3 players not in Person Names") that opens the team import.
- **Person Names editor**: optionally, a small face icon on entries that a Known Person links
  to, and a jersey icon for team players. This is just for display and is never saved.

The statuses are worked out in a pure, testable resolver (`PersonNamesLinkResolver`). Its
input is the Person Names lookup index plus each person's name and note. Its output is a
status for each person, the note updates to save, and the suggestions. It reruns whenever
Person Names, Known People or Teams change.

## What the link is used for

### 1. Applying faces and jersey numbers writes the full entry

When face groups or confirmed jersey numbers are applied, each person's linked entry (from
the resolver, so namesakes get the right one) writes **exactly what picking the name in the
Person Names picker writes**:

- Person Shown: the entry's name plus its synonyms, using the entry's spelling and casing
  (so a group called "støre" writes "Jonas Gahr Støre"), and
- Keywords: the `#keywords`, always, plus the categories when the existing "Add category
  names as keywords" setting is on, checked against the approved list the same way.

*Decided:* no separate setting for faces. The existing category setting covers both the picker
and faces.

Names that aren't in Person Names keep today's behaviour: the bare name only. An ambiguous
name writes the bare name and keeps its "Which Ole Olsen?" tag, rather than guessing which
entry's keywords to add.

To keep this to one code path, the "activation → fields to write" step moves out of
`MetadataPanel` into a shared helper that both the picker and `FaceRecognitionViewModel` call.
The Person Shown correction tracking (`AppliedPersonShownChanges`) has to record the
canonical name actually written, not the group's raw name. That needs care and tests.

### 2. Renaming

**Renaming in the Person Names editor:**

- The old name is kept as a `{synonym}` **by default**. That keeps lookups and links working,
  and photos already tagged with the old name still resolve.
- Right after the rename, a small chip appears on the row: *Kept "Kari Nordmann" as a synonym
  · Undo*. It stays for about ten seconds, or until the next edit, and is also reachable by
  hovering the row's synonym badge. Undo removes just that synonym and leaves the rename.
- If any Known People or roster players use the old name, a sheet **asks** whether to rename
  them too. It never renames them on its own.

**Renaming a Known Person or roster player** whose name is linked: **always ask** whether to
rename the Person Names entry as well (*decided*). The same keep-as-synonym default and Undo
chip apply when you say yes.

**Outside the app** (text editor, AI): rules 4 and 5 above handle it. If the old name was
kept as a synonym, the link survives and you get a "Rename?" prompt. If not, you get "Did you
mean…" suggestions. The format notes (below) tell people and AI models to keep the old name
as a synonym when renaming.

### 3. Duplicates

If two Known People resolve to the same entry, show "2 Known People share this name" with a
link to the existing merge feature.

## Removing the Known Person role

Do this only after Phases 1–2 have been used for a while, so the link has proven reliable.

**One-time move, started by you** (a sheet, not a silent migration, because it writes your
text file):

| Known Person has a role and… | What happens |
|---|---|
| is linked, and the entry has no `@title` | the role becomes the entry's `@title` |
| is linked, and the entry has the same `@title` | nothing; the role is just dropped |
| is linked, and the entry has a different `@title` | listed as a conflict; you pick one (Person Names is preselected) |
| is not in Person Names | the role is added to the person's notes ("Role: …") so nothing is lost (*decided*) |

All Person Names changes go out in one `saveTree` with the baseline check, so a file that was
edited meanwhile is never overwritten.

**After the move:**

- The Role field goes from `PersonEditSidebar`. The sidebar shows the linked `@title` instead
  (read-only, with "Edit in Person Names").
- Known People search matches the linked title instead of `role`.
- `KnownPerson.role` stays in the model **read-only**, so older JSON files, interchange
  packages and Macs still on an older version keep working. New saves stop writing it. If an
  imported package has roles, the same move sheet is offered.

## Importing a team into Person Names

**Where:** a button in the team editor, "Add to Person Names…". It's also offered right after
importing a team sheet, and from the "N players not in Person Names" count.

**Preview sheet** (nothing is written until you confirm):

- **Destination:** a category path, prefilled and editable, e.g. `Sport › Fotball › Brann`.
- One row per player and staff member, with a state:
  - **New**: will be added.
  - **Already here**: already under this team's category; no change.
  - **Elsewhere**: the name exists under a different category (a transfer, or a different
    person with the same name). You choose: *Move here*, *Add here too* (for a different
    person) or *Skip*.
  - **Staff**: added with their role as `@title` (e.g. `@Head coach`).
- Jersey numbers are **not** copied. They belong to the team and change between seasons.
- Players who were removed from the roster are **never** deleted from Person Names, because
  old captions still need them.

**Choosing the destination:**

1. If a category with the team's name (or a synonym of it) already exists under a sports
   category, use it.
2. Otherwise find the sport category: look for a container whose name or synonym matches the
   sport in **any** supported language (see *Category language* below). The top level is
   matched the same way (Sport, Idrett, Deporte, 体育, 스포츠, …).
3. If nothing matches, propose `[<Sport>] › [<sport name>] › [<team name>]` in the category
   language, and create whatever is missing.
4. Remember the chosen sport category for each sport in app settings (not in the text file),
   so the next team of the same sport lands next to it. If that category is later renamed,
   step 2 finds it again.

**Category language.** The language of your category names belongs to your list, not to the
app's interface. A Norwegian desk might run the app in English and still keep `Fotball`. So
this is handled as data, separately from translating the app:

- A built-in table holds the top-level and sport names in every language the app is meant to
  support: English, Norwegian, Swedish, Spanish, French, Chinese and Korean. For example:
  Football / Fotball / Fotboll / Fútbol / Football / 足球 / 축구. Matching always checks
  every language, plus any synonyms in your file.
- A **Language for new categories** setting in the Person Names pane: **Automatic** (the
  default) or a fixed language.
- **Automatic** picks the language whose names already appear most among your categories. If
  the list has none of them yet, it uses the app's interface language, and falls back to
  English.
- When the app itself gets translated later, these names don't need to go through the
  interface translation. They are just data, though translators can check them at the same
  time.

If a category still ends up in the wrong place, **Move to Category…** (below) fixes it in one
step.

The team is added as a `[Category]`, so the existing "Add category names as keywords" setting
decides whether tagging a player also adds the team and sport as keywords.

**Example.** Before:

```
[Sport]
	[Fotball]
		[Viking]
			Ole Olsen
```

Importing Brann (players Kari Nordmann and Ole Olsen, head coach Per Hansen), with Ole Olsen
marked *Move here*:

```
[Sport]
	[Fotball]
		[Viking]
		[Brann]
			Kari Nordmann
			Ole Olsen
			Per Hansen
				@Head coach
```

New categories and names are added after what's already there, in roster order (players,
then staff). Nothing is re-sorted.

**Writing:** one `saveTree(expectedText:)` against the text the preview was built from. If the
file changed in the meantime, the preview is rebuilt and shown again instead of overwriting.

## Moving a whole category in the editor

Today the editor can move a row up or down, indent or outdent it, and drag it. In a list with
thousands of names, dragging a category to a far-away place is awkward. Add **Move to
Category…** to the row's context menu, and a **Move To…** toolbar button with the shortcut
⇧⌘T (⇧⌘M is already Caption Workspace, and ⌥⌘M / ⌃⌘M clash with macOS's Minimize All and
with Return):

- It opens a searchable list of every category, shown with its path (e.g. *Fotball* with
  *Sport* in grey), plus keywords that already have children, "Top Level", and "New top-level
  category “…”" when the search names a category that doesn't exist.
- It moves the selected row together with everything under it: names, synonyms, titles,
  keywords and subcategories.
- Like every other editor change, it only reaches the file when you press Save, and Revert
  throws it away. The editor has no step-by-step undo.

The structured keyword editor uses the same component, so My Keywords gets this too.

## File handling

- **Watch the file in local mode** too, so AI and text-editor edits show up live, as they
  already do with iCloud on. *Done in Phase 1:* `KeywordListsLocalFileWatcher` watches the
  whole local Lists folder with FSEvents (the same `FolderChangeMonitor` the browser uses),
  so every list gets this, not just Person Names. It ignores the app's own writes (those
  already announce themselves), and a reload with unchanged text is a no-op. Saving in the
  editor still checks the file against what it loaded, so an outside edit made while you
  have unsaved changes is caught rather than overwritten.
- **Make the file easy to find**: "Reveal in Finder" and "Open in Text Editor" in the Person
  Names settings pane, if they aren't there already.
- **Format notes**: a short, plain description of the syntax, shown from the pane's info
  button and saved as `structured/Person Names format.txt` next to the list, so an AI model
  pointed at the folder can read the rules without an MCP. It includes the rename tip (keep
  the old name as a `{synonym}`) and says that the app tidies the formatting on save.
- **Photo Mechanic compatibility**: the file already contains `@title` and `#keyword` lines
  that Photo Mechanic would read as ordinary keywords. If you ever want to load the file into
  Photo Mechanic, an "Export for Photo Mechanic…" that drops those lines is a small,
  separate task.
- **Rewriting the whole file on save** stays as it is. A writer that only inserts the changed
  lines would keep hand formatting, but it's more code and more risk. Revisit if the
  normalisation proves annoying.

## Phases

Each phase can ship on its own, in its own PR.

0. **Move to Category… in the editor.** Small, independent, useful right away.
1. **Resolver, link notes, statuses and file watcher.** `PersonNamesLinkResolver` with tests
   for each rule and example above: same place, moved (shared and not shared), several
   places, synonym only, not found, suggestion ranking, team-category preference,
   Unicode/case. Adds the `personNamesLink` note to `KnownPerson`, the tags in Known People
   and the team editor, "Did you mean…", "Choose entry…", and "Add to Person Names…" (which
   opens the editor through the existing `.add(name:)` request). Also the local file watcher.
   *Writes nothing to photos, and nothing to the text file except through the editor.*
2. **Full-entry apply for faces and jersey numbers.** A shared activation-to-fields helper
   used by `MetadataPanel` and `FaceRecognitionViewModel`, with correction tracking on
   canonical names. Tests: a group named with a synonym writes the canonical name and
   `#keywords`; namesakes get their own entry's keywords; ambiguous names write the bare
   name; approved-list rejection; the categories setting; unlinked names unchanged.
3. **Team import.** A diff engine as a pure function (team + tree → proposed tree + row
   states) with tests, the category-language table and setting, then the preview sheet.
4. **Renames.** Keep-as-synonym default with the Undo chip, and the ask-first sheets in both
   directions.
5. **Role move and removal.** Move sheet, sidebar and search changes, `role` kept read-only.
6. **Optional later:** Person Names editor icons, "Export for Photo Mechanic".

## Decisions (2026-12-30)

1. **Keywords when applying faces:** always add the person's `#keywords`. Categories follow
   the existing "Add category names as keywords" setting. No setting specific to faces.
2. **Category language:** supported languages are English, Norwegian, Swedish, Spanish,
   French, Chinese and Korean. A setting defaults to Automatic (detect from the list), with
   English as the fallback. The editor gets Move to Category… so misplaced categories are
   easy to fix.
3. **Role move, people not in Person Names:** the role goes into the person's notes.
4. **Renames:** keep the old name as a synonym by default, with a temporary Undo chip.
   Renaming a Known Person always asks before renaming the Person Names entry.
5. **Namesakes and name changes:** links use the name first and the remembered category as a
   tiebreaker. A link only moves on its own when that's certain. Otherwise the app asks, with
   suggestions.

Nothing is waiting on a decision right now.
