# Events & Guest Lists — plan

Status: planned 2027-01-01. All six phases built 2027-01-01 on `t3/events-guest-lists-phase-1` (not yet seen in the running app).

## Why

Sports work has Teams plus Set Up Match. Someone shooting a red carpet, premiere, awards show, gala or
political event has nothing like it. The only way to get "the people who will be here" into naming
suggestions today is a Planning mission's *prioritized people*. That means making a planning clip
first, which nobody shooting an unplanned event will do. It also gives no overview of the guests.

An **Event** is the Team of event photography:
- a library object that lives independently of any working folder
- a folder sets one up the way it sets up a match
- it feeds the same priority-people machinery the rest of the app already uses

## Decisions (from the design discussion)

1. **Events live in a library, like Teams**, independent of work folders. A folder stores a reference plus a
   snapshot (like `MatchRoster`), so old folders keep their names if the event is later edited or deleted.
2. **Guests are names first.** Most users won't maintain a Known People database; many only use the
   Person Names list. Everything core (suggestions, captions, coverage) must work with names alone.
   Linking a guest to a Known Person is optional and only adds things on top.
3. **Coverage comes from metadata, not faces.** A guest counts as photographed when their name is in
   **Person Shown** on a photo. This also works for people who tag by hand or in Photo Mechanic.
4. **Guest lists don't pollute Person Names.** One-off guests stay in the event. Adding them to Person
   Names permanently is an explicit action (per guest or in bulk). A guest whose name matches a Person
   Names entry takes its spelling and category from there.
5. **Agents can add names, fully.** The typical case: the user gets a PDF of the official guest list and asks
   an agent to enter it. The agent reads the PDF itself; the app only needs a good bulk tool with
   dedupe, provenance and batch undo. Agents never write Known People IDs.
6. **Event type is a label, with built-ins plus custom.** Red Carpet, Premiere, Awards, Gala, Festival,
   Political, Other, plus any custom text. The type doesn't change behaviour; at most it pre-fills defaults
   (e.g. the caption template).
7. **Dates, not a bare year.** Events store a start date and an optional end date (festivals). The year filter
   and the Upcoming/Past split come from that.
8. **Reuse across editions**:
   - "Duplicate as next year's edition" copies the guests, roles and type, moves the dates forward,
     and resets coverage.
   - Guests can be dragged or copied between events; matching names are merged.
   - "Add guests from…" picks guests out of earlier events.
9. **Never push users into Known People.** No "remember this face?" prompts. At most a quiet
   "Add to Known People" action on a guest row.

## Data model (new `Models/EventRecord.swift`)

```swift
nonisolated struct PhotoEvent: Codable, Identifiable, Hashable, Sendable {
    var id: UUID
    var name: String                 // "Amanda Awards 2027"
    var kind: EventKind              // label only
    var startDate: Date?             // day precision; year filter derives from this
    var endDate: Date?               // festivals
    var venue: String?
    var city: String?                // caption + IPTC location defaults, optional
    var guests: [EventGuest]
    var captionTemplate: String?     // optional, pre-filled per kind
    var revision: Int                // stale-write protection, as Team
    var modifiedAt: Date
    var editionOf: UUID?             // set by "Duplicate as next edition"
}

nonisolated enum EventKind: Codable, Hashable, Sendable {
    case redCarpet, premiere, awards, gala, festival, political, other
    case custom(String)              // encodes as plain string; unknown strings decode as .custom
}

nonisolated struct EventGuest: Codable, Identifiable, Hashable, Sendable {
    var id: UUID
    var name: String
    var role: String?                // "actor", "Minister of Culture"
    var affiliation: String?         // "Film X", party, company
    var category: String?            // free text, like MissionPerson.category
    var knownPersonID: UUID?         // optional, never written by MCP
    var note: String?
    var provenance: GuestProvenance  // .user / .paste / .agent(batchID) / .copied(fromEventID)
    var needsReview: Bool            // true for agent/paste batches until accepted
    var addedAt: Date
}
```

Guests map 1:1 onto `MissionPerson` (name, role, category, knownPersonID) for the merge, so face naming and
caption `@` codes need no new concepts.

Name identity uses the same normalization as `FolderPrioritizedPeopleMerger.normalizedKey`.
"Possible duplicate" = diacritic- and case-insensitive equality, or edit distance ≤ 1 on names of 6+ characters.
Possible duplicates are flagged and never merged silently.

## Storage (`Services/EventStore.swift`)

Mirror `RosterStore` / `RosterLibraryPersistenceService` exactly:
- one JSON record per event plus tombstones (30-day retention)
- the local library at `Application Support/Aagedal Photo Agent/Events/events`
- optional iCloud sync through `CloudCoordinatedIO` (see the iCloud container gotchas memory: all I/O
  coordinated, or folders fork)
- a new `UserDefaultsKeys.eventsICloudEnabled` and a `.eventsLibraryDidChange` notification

Don't generalize RosterStore into a generic store in the first pass. Copy the pattern, then extract
a shared core later if the duplication hurts (it's heavily tested and load-bearing).

Per folder: `<folder>/.face_data/event_setup.json` →
`FolderEventSetup { folderURL, eventID, eventSnapshot: PhotoEvent, setUpAt }`. This is kept separate from
`match_roster.json`; a folder can have both (e.g. a sports gala).

## Integration points

- **Priority-people merge.** Extend `FolderPrioritizedPeopleMerger.merge` / `.slots` (Models/PlannedMission.swift)
  with a third source, event guests, after mission people and before or alongside the roster.
  - Badge = the guest's role, or the event name.
  - Consumers get it for free: `FaceRecognitionViewModel.prioritizedPeopleSlots` (~1162),
    `prioritizedPeopleSuggestions`, `BrowserViewModel` (~200), the face naming autocomplete, and
    caption `@<slot>` codes.
- **Missions.** A mission can reference an event (`eventID`) instead of copying names.
  The mission editor gets "Import from event…". Existing `prioritizedPeople` stays as-is.
- **Caption variables.** Add `{event}`, `{eventVenue}`, `{guestRole}`, `{guestAffiliation}`, modelled on
  `SportsMatchVariables`.
- **Face panel.** Add "Set Up Guest List…" next to "Set Up Match…" (ExpandedFaceManagementView ~361
  opens `MatchSetupView`). Add a matching `EventSetupView` sheet: pick an event from the library, or create one.
- **Date suggestion.** When a folder's capture dates fall within an event's start–end range and the folder has
  no event set up, offer it, like the planning/match suggestions.

## UI

- **Events library.** It sits in the same library window as Teams (TeamsLibraryView), as a sidebar section
  or segment: "Teams | Events".
  - Event list grouped by year, filters for Upcoming/Past/Year and type, plus search.
  - Event detail: header (name, type, dates, venue) and a guest table (name, role, affiliation, category,
    review badge, coverage count when set up in the current folder).
  - Multi-select guests → drag onto another event in the sidebar (copy; Option-drag moves).
  - "Duplicate as Next Edition", "Add Guests From…", "Add Selected to Person Names".
  - Paste/CSV import sheet: one guest per line, `Name — Role — Affiliation` or CSV columns. It runs the
    same bulk-add code path as MCP, with a preview of added/merged/possible-duplicate/skipped
    rows before commit. Reuse the TeamImportReviewView patterns.
  - Agent/paste batches show a subtle "needs review" badge with "Accept All" and "Remove This Batch".
- **Coverage overview (per folder).** A panel listing guests as photographed / not yet, with photo counts,
  driven by Person Shown across the folder's photos.
  - Click a guest to filter the grid to them.
  - "Not yet photographed" at the top is the point: "who haven't we got?".
  - Face thumbnails only when a face group carries that name.

## MCP (helper + `Services/Automation/MCPEventLibrary.swift`)

Mirror `MCPTeamLibrary`:
- same authorization store, a new Settings opt-in "Allow event creation and updates", and the same rule that
  iCloud writes go through the in-app review queue (`MCPTeamReviewQueue` pattern →
  `MCPEventReviewQueue`, `Automation/EventImports`)
- same revision/stale-write protection
- **Remember the MCP helper target uses explicit file membership**: add new files to it by hand.

Tools:
- `list_events`: filter by year, kind, upcoming/past, or text.
- `get_event`: includes guests and revision.
- `create_event`: name, kind, dates, venue, optional initial guests.
- `update_event`: header fields only.
- `add_guests(eventID, revision?, guests: [{name, role?, affiliation?, category?, note?}])`: up to 2,000 per call.
  - Normalized dedupe against the existing guests.
  - Returns `{added, merged, possibleDuplicates, skipped, batchID}` so the agent can report accurately.
  - Idempotent: re-sending the same batch adds nothing.
  - Guests are marked `.agent(batchID)` and `needsReview = true`.
- `remove_guests(eventID, guestIDs | batchID)`: batch undo.

There is no `knownPersonID` in any MCP input. Tool descriptions tell the agent to copy names exactly as printed
and to put titles/roles in `role`, not in `name`.

## Phases

1. **Model + store + library UI:**
   - PhotoEvent/EventGuest, EventStore with local + iCloud, tombstones
   - Events section in the library window with create/edit, guest table, paste import, duplicate edition,
     drag/copy between events
   - Tests: codec round-trip (including custom kind), store load/upsert/delete/tombstones, dedupe/
     possible-duplicate rules, duplicate-edition date shift
2. **Folder setup + suggestions:**
   - FolderEventSetup + EventSetupView + the face panel entry point
   - merger third source → face naming suggestions, badges, `@` codes
   - caption variables
   - mission "Import from event…"
3. **Coverage:** Person Shown-based coverage panel + grid filter by guest.
4. **MCP:** MCPEventLibrary tools, review queue, provenance/needs-review UI, batch undo, Settings opt-in.
5. **Known People (optional extras):** link a guest ↔ Known Person (suggested by name, confirmed by the user), a
   recognition boost for linked guests (boost only, never a limit), and face thumbnails in coverage.
   Consider this as the context that lets the gated-off Red Carpet lens come back (see the secondary lenses memory).
6. **Polish:** date-based event suggestion, CSV column mapping, "Add Selected to Person Names".

Every phase:
- `String(localized:)` for all UI strings
- translations via docs/localization.md (nb/de/fr/es/zh-Hans, German uses "du")
- tests in existing test files, or new files added to the test target by hand (explicit membership)

## Open questions

- Coverage across folders: an event shot over several folders or by several photographers. Should
  coverage be per folder only (phase 3), or aggregated across every folder that set up the event?
- Should `Teams | Events` share one library window, or should Events get its own window and menu item?
- Should event guests appear in the Person Shown autocomplete everywhere while the folder has the event set up,
  or only in face naming? (Proposed: everywhere, ranked first.)
- Do event type defaults need anything beyond a caption template (e.g. IPTC Event field, keywords)?
