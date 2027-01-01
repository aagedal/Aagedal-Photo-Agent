# Changelog

All notable user-visible changes are documented here. Signed, notarized DMGs are self-hosted and delivered as in-app updates via Sparkle.

## Unreleased

## 3.0.1 — 2027-01-02

A bug-fix and face-review update for 3.0. It fixes a crash in the Teams editor and several other
crash and freeze paths, makes naming faces and players quicker, and adds search by image content.

### Highlights

- Fixed a crash when switching teams in the Teams editor while a player field was still being edited. The unconfirmed value is now kept on the team you were editing instead of landing on a player in the other team. The same problem is fixed in the template editor, variable rules, import date groups and Batch Rename.
- Fixed crashes when deleting faces from the Face Bar, auto-refreshing a folder or batch renaming while metadata was still loading, and when a file name appeared twice in a manual sort order.
- Fixed freezes in Refine, Known People, the watermark preview, leaving Develop and the scopes, and in validation or rename patterns that took too long to match (now stopped after 50 ms).
- The "Multiple" badge in the batch editor now lists each value found in the selection. Click one to use it on every selected photo, or clear the field on all of them.
- Face review: drag a review card's picture onto the right group when the suggestion is wrong. A new "Not named yet" section lists unnamed groups, and Return names an unmatched face.
- Sports: review shirt numbers without setting up a match, pick the match from suggested teams or neighbouring folders, and see shirt numbers on face tiles.
- Named face groups in the folder are suggested in Person Shown, in @ mentions and in Caption autocomplete.
- Search photos by what is in them: choose Image Content in the search field's menu and describe the photo, in any of the app's languages. The search model downloads on first use and runs on this Mac.

### Changes since 3.0.0

- Teams editor: switching teams while a player field was still being edited crashed the app, or saved the unconfirmed value onto a player in the other team. Rows are now tracked by player, and the pending value is saved to the team being left. The same fix applies to the template editor, variable prefix/suffix rules, import date groups and Batch Rename components (#195).
- A brush mask with out-of-range values in its XMP or JSON sidecar no longer crashes browsing, opening or exporting the photo (#195).
- Validation-profile patterns and Batch Rename substitutions stop after 50 ms instead of freezing the app. A validation rule that times out is reported as "could not be validated", and a rename that times out is blocked for that file (#195).
- FTP uploads ignore settings in a personal `~/.curlrc` that could weaken FTPS, and a timeout is no longer reported as "server unreachable" (#195).
- Experimental MCP: a path outside every authorized folder is now refused before the disk is checked, so a client can no longer learn whether that path exists (#195).
- Experimental MCP: with the team library in iCloud, an update that only changes a team's emblem is now queued for review instead of being answered with an earlier decision (#201).
- Deleting faces from the Face Bar, auto-refresh and Batch Rename no longer crash while a folder's metadata is still loading. Auto-refresh keeps ratings, labels, metadata and edits made while it was reading (#198).
- Manual sort order and rename keep each file once when a file name appears twice in the saved order (#198).
- Freezes fixed: Refine's face matching runs in the background with a spinner; Known People reloads in the background after changes; watermark images load in the background for the live preview (export still waits for them); leaving Develop and the CPU scope no longer block the app (#198).
- In the jersey queue, Undo no longer removes faces that a running scan added after that step (#198).
- In the batch editor, the "Multiple" badge on a text field opens a list of the values in the selection with a photo count, most common first. Clicking a value saves it to every selected photo, with its variable anchors. "No value (clear on all)" empties the field on all of them (#196).
- Variable anchor popovers are no longer cut off, long translated labels wrap, and empty anchors show a grab handle with hand cursors when you hover over them (#194).
- Sports queue: **Continue Without Match** reviews shirt numbers without choosing teams. A name given to a number is kept for that folder only and suggested for every reading of that number. The Sports lens moves on to the face queue when the jersey queue is empty (#197).
- Sports queue: before a match is set up, it suggests matches from teams whose players are recognised in the folder and from matches saved in neighbouring folders, and offers Team 1 / Team 2 pickers in place (#199).
- Face tiles in the Sports lens show the shirt number read for that face (#199).
- Face review: a **Not named yet** section lists unnamed groups no other question covers. Return or E names the group or merges it into an existing name, Delete leaves it out of Person Shown, and both can be undone (#197).
- Unmatched Faces: Return, or Name… in the context menu, moves the selected faces to a new group with the name field open (#199).
- Named face groups in the current folder are suggested in the Person Shown field, in @ mentions and in Caption autocomplete, the most often seen person first (#199).
- Drag a face review card's picture onto a group in the Face Bar or the group overview: a face moves to that group (or counts as Yes on its own group, or is rejected on Unmatched), and a whole group merges into it. Shirt-number chips can be dropped on Face Bar groups too. Every drop can be undone (#200).
- Going back to the review queue no longer scrolls the face group overview away from where you had scrolled (#200).
- **Image Content search:** the toolbar search field has a menu to switch between Filenames & Metadata (unchanged) and Image Content. Image Content finds photos by a description of what is in them, best matches first; Show All Photos Ranked lists every photo in order, and rating and label filters still apply. It uses Apple's MobileCLIP model (about 200 MB), downloaded on first use from the grid banner or Settings › General › Content Search. Queries in other languages are translated to English on this Mac with Apple Translation. The search index is kept in Application Support; nothing is written to photos or sidecars (#202).

## 3.0.0 — 2026-12-31

Photo Agent 3.0 is a large update for 2.x users. **Back up first:** 3.0 replaces 2.x, shares its
data, and older versions may not understand data written by 3.0. Export Known People, templates
and keyword lists from Settings, or copy `~/Library/Application Support/Aagedal Photo Agent/`.
If you sync through iCloud, update every Mac to 3.0. See [known limitations](docs/limitations-3.0.md).

### Highlights

- Before updating from 2.x, back up: 3.0 shares your data and older versions may not read what it writes. Export Known People, templates and keyword lists from Settings. If you sync through iCloud, update every Mac.
- Now in Norwegian (Bokmål), German, French, Spanish and Simplified Chinese as well as English. Metadata written to photos is never translated.
- Faces: a review queue for confirming names, possible matches and merges with the keyboard. Known People names groups instead of merging them and learns from your "no" answers.
- Sports: a Teams library with team sheets and emblems, match setup in a few clicks, players suggested from shirt numbers, and Person Names linked to Known People and teams.
- Caption Workspace: work through a folder with a field navigator, validation, Save & Next, Write & Next, Copy Previous and Fix Next Issue.
- Voice memos: Sony camera voice memos stay paired with their photos, play in Caption, and can be transcribed on this Mac with Apple Speech or Whisper, one photo or a batch at a time.
- Dictate a description with Apple Speech or Whisper, in any language Apple dictation supports. The text goes in at the cursor.
- Image Analysis: pixel views, metadata and content-credential inspection, annotations and measurement, timeline and map context with sun direction, and PDF reports.
- Compare two photos side by side, stacked or with a wipe, and keep named Develop versions of a photo.
- Batch Rename with reusable recipes; RAW+JPEG pairs, XMP sidecars and voice memos keep their names together.
- Import photos and videos from Instagram and X posts with the original and its source kept alongside.
- Extract full-resolution stills from videos, with frame timecode markers and 16-bit JPEG XL output.
- Text watermarks, several structured keyword lists at once, and IPTC Media Topics in all published languages.
- Keyboard shortcut editor with a live keyboard preview, and search in Settings.
- Smaller conveniences: type exact values into Develop sliders, eject the memory card when an import finishes, and see roughly how long an import has left.
- Face blurs (Anonymizer) are kept in every export, upload, preview and drag-out, and a render that cannot apply them is refused.
- FTP uploads use a temporary name until complete, retry only what failed, and explain each failure. New servers default to FTPS; SFTP was never supported and old SFTP profiles are flagged.
- Paste IPTC, templates and Develop paste now reach RAW files through their XMP sidecar, and RAW+JPEG pairs keep separate develop settings.
- Hundreds of reliability and speed fixes across browsing, metadata saving, Develop, export, import and quitting, so edits land on the right photo and are never silently lost.
- Experimental: read-only local automation for MCP clients, and C2PA signing (still a preview).

### Changes for 2.x users

- Face scans default to **Fast**, which scans each photo once. For group shots with small or turned faces, choose **Thorough** under Settings ▸ Face Recognition ▸ Scan Mode.
- Develop **Save** writes into the Export Location folder (by default a sub-folder named after the format, such as `Edited_JPEG`) instead of `Edited/`, and never overwrites a file.
- SFTP servers were never supported (macOS's built-in `curl` has no SFTP). Existing SFTP profiles are flagged with a one-click switch to FTPS.
- Your metadata panel keeps showing every field it showed in 2.x. New fields can be hidden in Settings ▸ Metadata.
- Colour labels are written with Photo Mechanic's names (Red, Yellow, Green, Blue, Purple) instead of Adobe Bridge's (Select, Second, Approved, Review, To Do). Labels from either app still read as the right colour. If you work with Bridge, choose the Adobe Bridge names in Settings ▸ Metadata ▸ General ▸ Color Labels, or Bridge shows the labels as white.
- If you used a 3.0 beta and never changed which metadata fields show, the panel now shows every field. Hide the ones you don't use in Settings ▸ Metadata.

### Not in 3.0

- Deadline Workspace moves to 3.1. Normal FTP/FTPS upload is unchanged.
- The Description Assistant (AI grammar, wording and captions from the image, and its model downloads) moves to 3.1. Dictating a description is unchanged.

### Changes since 3.0.0-rc.3

- The app is now available in Norwegian (Bokmål), German, French, Spanish and Simplified Chinese, in addition to English. It follows your macOS language order by default. Choose another language in Settings › General › Language (restart required), or per app in System Settings › General › Language & Region. Only the interface changes; metadata written to photos, keyword lists, Person Names and file names are never translated.
- Settings that follow the system language (the caption language before you pick one, IPTC Media Topics and geocoded place names) follow your Mac's language order, not the app's language, so changing the app's language never changes what is written to photos.
- Colour labels are now written with Photo Mechanic's names (Red, Yellow, Green, Blue, Purple, Cyan, Brown, Trash) by default. Settings › Metadata › General › Color Labels switches to Adobe Bridge's names (Select, Second, Approved, Review, To Do) or your own. Labels written by either app are still read as the right colour, as are Photo Mechanic's older Winner … Extras names (#188).
- "Not ‹Name›" on a face tells Known People that the face is not that person. Look-alikes, such as teammates with the same hair and kit, are then no longer named as that person. "No" answers in the face review queue are remembered the same way, and a person's Known People page lists the rejected faces so they can be removed (#178).
- Automatic face grouping is stricter, so look-alike teammates are less often put in one group. It applies to new scans and rescans (#177).
- Move to New Group and Name… (Shift-Command-G) moves the selected faces to a new group and opens its name field (#177).
- Describing a photo by voice is quicker: recording starts when the dictation strip opens above the microphone button, Return inserts the text at the cursor instead of replacing the description, and Esc cancels. Whisper dictation works again, and every language Apple dictation supports can be chosen (#179).
- Applying a Develop Template or pasting Develop settings from a RAW file onto a JPEG (or the other way round) no longer leaves the Temperature and Tint sliders without effect (#180).
- Correcting a number in the jersey review queue always saves. Deleting face data keeps the match setup and number corrections, and jersey data can be deleted separately from face data (#181).
- Face management: Match Setup is in the toolbar, the preview (eye) button is gone (Space and double-click still preview), and while a review queue is open the external clean feed shows the photo being reviewed (#182).
- Scanning faces and jerseys together no longer asks for confirmation first.
- Review queues keep their order while you work and stay on the next item after a decision. L moves a question to the end of the queue for now, and P names a player who wears a number nobody on the team sheet has. The face review queue marks the group a "Yes" would change, and team-sheet players are suggested ahead of other Known People (#183).
- Teams can have an emblem (up to three colours in one of twelve flag layouts), shown in the team lists, Match Setup and the jersey queue. The Teams manager is larger, and pending team imports show a badge instead of a Review Imports button (#183).
- The face review queue offers players whose shirt numbers are in the photo as answers (keys 2–4), shows a larger preview of any face when the pointer rests on it, and shows more around each face (#184).
- The expanded face view shows how many photos still need names written to Person Shown, and has its own Write Names button. "Append Names" is now called "Write Names" (#187, #191).
- The expanded face view has a match row: pick Team 1 and Team 2 (or a start list) from a searchable list, or create a team by typing its name. Sharpness and Sort Groups moved to the window toolbar. The sidebar hides while the expanded face view is open (#189, #191).
- Teams have a Women, Men or Mixed category instead of carrying it in the name. New metadata variables {team1}, {team2}, {match} and {teamCategory} insert the current match (#189).
- In the review queues, a click on a card's pictures selects it and a double-click opens the photo. Confirming answers is faster in large folders (#191).
- Picking teams or editing a team sheet no longer takes away Command-Z in the review queues when Known People names groups again, and switching folders no longer matches Known People before the new folder's team sheets have loaded.
- Approving a team update from an automation client keeps a category or emblem you set while it was waiting, unless the update changes them.
- What's New mentions the new languages, face review, Teams and the colour label names.
- The Description Assistant is hidden until 3.1: the wand beside Description, Improve Descriptions with AI…, its two Settings pages, and the vision model in Advanced Auto Draft. Dictating a description still works, and downloaded models and presets are kept.
- The language of the "From left:" phrase is now chosen under Settings › Metadata › Variables › Left-to-Right Names.

## 3.0.0-rc.3 — 2026-12-30

This third release candidate for 3.0.0 reworks face review around a new review queue, links Person Names with Known People and team sheets, and makes the app smaller by downloading the face model on first use. See [known limitations](docs/limitations-3.0.md). Back up application data and test with copies of photos: this release candidate replaces the stable app and shares its data locations, and older versions may not understand data written by 3.0.

### Highlights

- New face review queue next to the face groups: confirm or correct names Known People gave, possible matches, doubtful faces, and groups that may be the same person, with keyboard answers, naming as you go, and undo.
- Known People no longer merges face groups. Only the best match is named, the rest are offered for review, and faces from the same photo are never grouped together.
- Person Names now works with Known People and team sheets: see where each person is, add missing players and staff from a team under its sport category, and move names between categories.
- Jersey review: confirmed numbers place the face in the face groups, numbers can be reviewed while scanning, and the queues follow the browser's star, label and filter settings.
- The AuraFace face recognition model is now downloaded from Hugging Face on first use instead of being bundled, making the download over 100 MB smaller.

### Changes since 3.0.0-rc.2

- The AuraFace face recognition model is no longer bundled. It is downloaded once, pinned to a reviewed version and checked before use, with progress shown in the sidebar and in Face Management (#170).
- Typing @ or # in a description with no Person Names or keyword list set up shows a subtle hint with a link to Settings (#169).
- Face review undo (Command-Z) is no longer offered once a scan has added faces or numbers since the answer, so undoing can't remove them.
- Yes to a Known People suggestion only merges into a group that is still that person. If you have taken the name off that group, the suggested group is named instead.
- Merging face groups keeps the "not this person" and "not the same person" answers you gave for either group.
- Naming an unnamed group in the face review queue after someone another group already has merges the whole group into that person, as the prompt says, instead of moving only one face.
- Adding team members to Person Names no longer risks overwriting the list when it couldn't be read; it shows an error instead.
- Opening Person Names from a tagged name no longer shows an empty, greyed-out list.
- Person Names: Move to Category… (Shift-Command-T, or right-click a row) moves a name or a whole category, with everything under it, into another category or a new one.
- Known People shows where each person is in Person Names, and marks people who aren't there, seem to have moved, are listed under another name, or share their name with someone else. The person's sidebar can show them in Person Names, pick the right entry, or add them.
- The team editor marks players and staff who aren't in Person Names. "Add to Person Names…", or a click on a marked name, adds them under the team's category (for example Sport › Fotball › Brann) after a preview of what will be added, moved or left alone. Coaches get their role as their title.
- Sport categories are recognised in English, Norwegian, Swedish, Spanish, French, Chinese and Korean, and new ones follow the language already in your list. "New categories in" in the Person Names settings picks a fixed language instead.
- With list sync off, keyword lists and Person Names edited in another app, such as a text editor or an AI tool, update in Photo Agent right away.
- Known People no longer merges face groups. When several groups look like the same known person, only the best match is named, and the others are offered for you to confirm. Matching compares several faces of a group with several photos of the person, so one wrong photo in Known People no longer pulls strangers in.
- Faces: a new face review queue next to the groups asks about names Known People gave on its own, groups that may be a known person, faces that may be in the wrong group, unmatched faces that look like a named person, and groups that may be the same person. Use Return for yes, Backspace for no, 2 for the other person, and Command-Z to undo. It can be hidden to a thin strip.
- The face and jersey review queues can be widened (X, or the arrows button) to show the zoomed face or number next to the whole photo.
- Faces in the same photo are never grouped together, and a face you take out of a group stays out of it. Groups you mark as different people, and people you reject for a group, are not suggested again.
- A new face that is about as close to two differently named people is left unmatched instead of guessed, and the review queue asks.
- "Add to Known People" leaves out uncertain faces and faces that don't look like the rest of the group, and adds at most 12 photos, chosen to differ from each other. Known People marks photos that don't look like the rest of a person's photos, so they can be removed.
- Known People shows a person's face samples once, always open under the main picture, instead of twice with one copy collapsed.
- Match Setup has a searchable team list showing each team's kit colour and sport.
- Planning uses the same team list for a mission's match or startlist, and only offers opponents from the same sport.
- Face Management outlines the group a prioritized name goes to, and dims the selection in whichever of the faces and the jersey review queue isn't receiving keyboard shortcuts.
- The jersey review queue's shortcuts work again right after closing Match Setup or full screen, and a click anywhere in the queue activates them.
- The jersey scan button stays on when the face manager is expanded or collapsed.
- Jersey numbers can be reviewed while the scan is still running. New ones join the end of the queue, and your decisions are saved along the way.
- The jersey review queue tells you when a match has to be set up first, with a button to do it.
- Numbers nobody on the team sheet wears now come last in the jersey review queue, so misread ones can be corrected and confirmed there. Repeated misreadings can be rejected together. This replaces the "Not on a team sheet" list.
- Photos that list the same person twice in Person Shown no longer fail with "The file couldn't be opened because it isn't in the correct format" when names are saved. The repeat is removed instead.
- Pressing Backspace with faces selected now asks before deleting them.
- Backspace, right above Return, is now the shown shortcut for rejecting a jersey number. N still works.
- Naming a face in full screen opens the name field next to that face and outlines it, instead of in the middle of the photo.
- Jersey numbers opened in full screen are outlined like faces, and the arrow keys step through all of the group's photos, both faces and numbers.
- Left-to-right names (@lr) now include players recognized only by a confirmed jersey number, placed by where the number is in the photo.
- The "From left:" phrase follows the caption language you chose in the Description Assistant, and you can write your own under Settings > Metadata > Variables.
- Typing @ in a caption offers everyone in the photo as one "All" row, even without recognized faces. Typing @all does the same.
- Teams: a newly added coach, staff or player row no longer disappears before you have typed a name.
- The jersey review queue shows your latest decision at the top, and Command-Z or Undo takes it back. Press it again to go further back.
- Match Setup shows each team's kit colour across the top of its card, with a note on whether it matches the shirts in the photos, and lets you correct it there. This replaces the separate "Confirm team colours" step.
- Local automation (MCP) can add, change and remove coaches and staff on a team, and includes them when reading one.
- Match Setup can filter teams by sport before any team is chosen.
- The priority names above the face groups show which group a click will name, only act on a selected unnamed group, and offer Undo.
- Jersey-number thumbnails in a face group can be selected by click or arrow keys, previewed with Space, removed with Delete, and corrected or moved to another person from their right-click menu.
- "Name from Team Sheet" shows both full team sheets, including coaches, so you can click a name. Typing a number or part of a name still works.
- Correcting a number in the jersey review queue always selects the current number, so you can type the new one straight away.
- Jersey numbers can be added to a folder whose faces are already scanned, keeping face groups, names and earlier number decisions. Turn on the jersey button and press Scan, or choose "Scan Jerseys Only" from the scan menu.
- Faces: a small "?" marks faces that only loosely fit their group or look more like another named person, and jersey numbers that were hard to read. Right-click a marked face and choose "This Match Is Right" to clear it.
- The jersey button is on again when you open a folder that was scanned for jersey numbers, also after restarting the app.
- After you set up a match, the jersey review queue selects its first item, instead of keeping an earlier one that the new order moved down the list.
- The expanded jersey review queue shows the number as a large badge above the player's name, with larger buttons and key hints.
- The face review queue now looks like the jersey review queue: Yes is the highlighted button with a checkmark, every question shows its explanation and buttons, and the expanded queue uses the same large text and buttons.
- The face review queue offers other people a face or group looks nearly as much like as quick answers next to Yes (keys 2 and 3), with their Known People pictures.
- In the face review queue, a face that is someone else gets a group of its own with "New person" (Backspace), ready to be named. "Unmatched" (U) still moves it to Unmatched.
- The face review queue no longer asks about groups whose faces are all hidden by the sharpness filter, and the zoomed face always matches the face outlined in the photo.
- Labels on the other numbers in a jersey review photo stay on one line.
- Face management shows the star, colour label and filter menu in the toolbar, and the face and jersey review queues only ask about photos that pass these filters. Rate or label your selects, filter to them, and review just those. A filter icon in the queue's header shows when this is on.
- The active jersey review card shows which team a number was read for, in the team's kit colour. Click it or press T to switch to the other team's player with the same number. When the other team has nobody with that number, the card says so.
- Resting the pointer on a face in a face group shows more of the photo around it, such as the hairline and shirt, without opening the photo.
- Face management's top bar uses icon buttons, so it no longer wraps when the review queue is wide. The face, group and selection counts are in an overlay at the lower left of the groups, as in the browser. The "Merge split groups" button is gone.
- The face review queue can name a face or group as you answer: press E or click "Name…" and type the name, with the same suggestions as on a group card. A face in an unnamed group stays there and the group gets the name; a name another group already has moves the face there, or merges the group into it; a new name gives the face a group of its own.
- Moving through the face or jersey review queue scrolls the face groups on the left to the group the question is about, and marks that group with a yellow outline: the group a Yes puts the face in, merges it into or names.
- While you type a name in the face review queue, the arrow keys move through the name suggestions instead of to the next question.
- The active card in the face review queue now stays fully in view as you move up and down the queue. Before, it could end up partly scrolled out after growing into its large layout. Cards taller than the queue are shown from the top.
- Confirming a jersey number also places the face in the face groups. It joins the player's group if there is one; otherwise its unnamed group gets the player's name, and a face in Unmatched or in someone else's group starts a new group named after the player. Undo puts the groups back too.
- The jersey review queue marks in the face grid where a number will go, with the same yellow outline, and notes what confirming does, such as "→ Nora Mørk" on a group it names. A group that confirming would create shows as a dashed placeholder card where it will appear. A player with no face to group shows as a dashed card in Confirmed players.

## 3.0.0-rc.2 — 2026-12-28

This second release candidate for 3.0.0 polishes Develop AI masking, metadata templates, Person Names, and inline caption mentions. See [known limitations](docs/limitations-3.0.md). Back up application data and test with copies of photos: this release candidate replaces the stable app and shares its data locations, and older versions may not understand data written by 3.0.

### Highlights

- Upgraded Develop AI masking with optional on-demand BiRefNet Lite, SkySeg, and SAM 2.1 Large Core ML models, fast Oklab Guided Filter edge refinement, click and drag-box object selection, Neural Engine warm-up, improved layer strip reordering, and split Develop Sliders and Masking Models settings.
- Metadata Template editor now adds a live example preview column with editable sample photos and Apply Mode switching alongside live curly-brace variable autocomplete with ranking and format placeholder selection.
- Added Person Names (renamed from Structured Person Shown) with optional person titles, title-formatted list variables, configurable list variable separators, inline @person and #keyword mention suggestions in Description and Extended Description, capsule source badges, editor search with quick-add, and drag-and-drop reparenting.
- Moved Keyboard Shortcuts into its own dedicated window, updated bundled llama.cpp with sibling-app Whisper and local model discovery, and resolved Whisper artifact signature verification failures.
- Broad pre-release bug fixes across AI mask NaN safety, point removal, and version session concurrency, template autocomplete and preview parity, inline mention popover lifecycle and Nordic character folding, variable provenance tracking, voice memo transcription races, and iCloud preference sync.

### Changes since 3.0.0-rc.1

- Upgraded Develop AI masking, layer strip & Settings (#166, #167, #168): adds optional on-demand BiRefNet Lite (Subject/Background), SkySeg (Sky), and SAM 2.1 Large (Object click and drag-box selection) Core ML models with Oklab Guided Filter edge snapping, Neural Engine warm-up, download progress overlay banners, and a cleaner Size picker; splits Settings → Develop into Sliders (with drag-to-reorder) and Masking Models tabs; improves Develop layer strip UX and named version saving.
- Metadata Template editor live preview & `{` autocomplete (#168): adds a toggleable live preview column (`TemplatePreviewEvaluator`, `TemplateEditorPreviewColumn`) showing real variable resolution, conditional affixes, person titles, list separators, and Replace/Fill Empty/Append behavior against editable sample presets; adds live `{` variable autocomplete popover with compatibility filtering, ranking, and `{date:FORMAT}` selection; recognizes `{persons:title*}` in placeholder validation.
- Person Names optional titles, list separators & inline mentions (#163, #164, #168): renames Structured Person Shown to Person Names with `@title` entries and `{persons:title}`, `{persons:titleFirst}`, `{persons:titleAfter}` variables; adds configurable list variable separators; adds Slack-style `@person` and `#keyword` inline mention suggestions with tree paths and usage memory in Description and Extended Description; adds capsule source badges, editor search with quick-add, drag-and-drop reparenting, and faster structured editor scrolling/selection.
- Runtime, shortcuts & provenance hardening (#165): moves keyboard shortcut configuration into the dedicated Keyboard Shortcuts window; fixes Whisper runtime signature verification, updates bundled llama.cpp to build 13735, modernizes recommended local models, and discovers verified Whisper and GGUF/MLX models from sibling apps; fixes Window menu, slider leak, voice memo sync, `ProvenanceTextView` editing/lifecycle, and variable provenance persistence/staleness/resolution order.
- Final RC 2 audit fixes: enables right-click AI mask prompt point removal with leading-positive guard, sanitizes FP16 `NaN` values across Core ML/Vision/Guided Filter math, preserves boxed objects during SAM 2.1 Add+Subtract refinement, fixes left-to-right Develop layer strip reordering and `DevelopVersionSessionCoordinator` concurrency/cancellation races, makes Core ML model install cancellation-aware and atomic, fixes Develop Sliders drag cancellation and no-op drops; fixes template autocomplete mouse clicks, mid-token `{var}` replacement, `[bracketed]` wire templates, Shift/IME handling, `{field:headline}`, and preview pre-token expansion order; fixes inline mention popover dismissal on window resign key, Nordic `ø`/`æ` search folding, UTF-16 surrogate-safe provenance diffs, serialized provenance sidecar writes, upstream sports-number/voice-memo preservation on span updates, embedded newline sanitization in structured `.txt` files, `StructuredKeywordEditor` save durability on tab/window close, voice memo photo-switch/locale-sync races, `ManagedWhisperSetupModel` corrupt-local + shared recovery, `PreferencesSyncService` offline deletion sync, `KeyboardShortcutEditorView` text-field recording cancellation, and `Metadata → Structured Keywords` when the main window is closed.

## 3.0.0-rc.1 — 2026-12-27

This first release candidate for 3.0.0 brings 3.0 testing to feature freeze. See [known limitations](docs/limitations-3.0.md). Back up application data and test with copies of photos: this release candidate replaces the stable app and shares its data locations, and older versions may not understand data written by 3.0.

### Highlights

- Tracked metadata variable provenance with instant variable processing, conditional non-empty prefixes and suffixes, a Metadata Variables settings tab, display-only provenance highlights with hover Update and Detach popovers, and Retry/Discard controls in the Needs Attention sheet.
- Organize metadata editing now auto-writes changes immediately with an animated save confirmation indicator, an orange force-embed confirmation popover for C2PA-protected photos, clickable Copy popovers on keyword and person chips, and quick provider, model, and language controls for Description transcription and Apple Speech.
- Planning timeline lets you hold Space while dragging out a new clip to reposition it cleanly, and Organize adds a horizontally scrollable tab strip, full-cell grid scroll reveal above the bottom bar, matched trailing justified rows, and reliable Full Screen exit selection restore.
- Updated SwiftMediaMetadata to 3.1.5, fixing WebP EXIF and GPS writing on files with framed EXIF headers alongside faster MXF parsing, broader MXF codec and ProRes 4444 alpha detection, Matroska attachment metadata, and full fragmented MP4/MOV durations.
- Broad stability, safety, and performance fixes across Metal rendering, C2PA signing, XMP/IPTC description conflict normalization, multi-creator integrity, and memory safety.

### Changes since 3.0.0-beta.13

- Tracked metadata variable provenance, conditional affixes & transcription quick controls (#162): defaults newly created metadata templates to Process variables instantly while storing exact UTF-16 variable spans strictly in `.photo_metadata/<filename>.meta.json` (never writing raw tokens into IPTC/XMP), adds dependency-ordered cascading updates, live transitive staleness detection, in-app edit span shifting/detaching, external-edit archival to Saved Variable Anchors, a Settings → Metadata → Variables tab with conditional non-empty prefix/suffix rules and per-template overrides, a `{ } Variables` provenance overlay with dashed fresh/stale underlines and hover Update/Detach popovers, Retry/Discard actions in the Variable Processing Needs Attention sheet, clickable Copy popovers on keyword and Person Shown chips, and inline Provider/Model/Language controls in Transcribe Description and Apple Speech settings.
- Organize auto-write, Planning Spacebar clip move & browser polish (#160, #161): hides the manual Write button in Organize automatic modes with an animated save confirmation indicator and an orange C2PA force-embed confirmation popover; adds Spacebar repositioning while dragging out new Planning timeline clips (with post-drag grace guards against modified Space chords and text fields); adds full-cell grid scroll reveal above the floating bottom bar, matched trailing justified row heights, reliable Full Screen exit selection restore, scalar whitespace replay and `Localized Titles` history support, GPS half-to-even read-back verification, and CR/CRLF + outer-whitespace normalization in XMP/IPTC description conflict detection (eliminating false banners on Photo Mechanic captions).
- Codebase hardening, Metal/C2PA/metadata reliability & warning cleanup (#157, #158, #159): adds a horizontally scrollable browser tab strip, resolves compiler warnings across the app target, and fixes Metal LUT texture races (3-slot ring buffer), 17-slot mask buffer eviction, async live snapshot readback, EXIF orientation-6 crop inversion, C2PA atomic same-volume staging and certificate-derived COSE algorithms, FTP C2PA provenance and Keychain reload on retry, multi-creator data loss across models/views, `isSaving` batch deadlock, XMP precedence over legacy IPTC-IIM, import `.historyOnly` persistence, `FolderRedactionScanner` fail-open tail scan, `PreferencesSyncService` self-push loop, Deadline resume reservation, ViewModel/SwiftUI lifecycle leaks, and unsafe pixel/buffer handling.
- SwiftMediaMetadata 3.1.5 & release-candidate channel support: updates `SwiftMediaMetadata` from `3.0.1` to `3.1.5` (fixing WebP EXIF/GPS writing when `EXIF` chunks carry non-bare-TIFF framing headers such as `"Exif\0\0"`, plus bounded/indexed MXF parsing, SMPTE RP 224 MXF codec detection, ProRes 4444 alpha detection, Matroska attachments, and fragmented MP4/MOV durations); extends Sparkle prerelease channel opt-in and release validation/packaging scripts to support `-rc.<N>` release candidates on the `beta` channel.

## 3.0.0-beta.13 — 2026-12-25

This thirteenth public beta continues 3.0 testing. See [known limitations](docs/limitations-3.0.md). Back up application data and test with copies of photos: this beta replaces the stable app and shares its data locations, and older versions may not understand data written by 3.0.

### Highlights

- Upgraded Develop masking with smoother brush/eraser strokes, improved luminance-range feathering (fixing low-feather pixelation and mask overlays), collapsible Luminance Range controls, better highlight recovery, zoomed interaction fixes, and per-image RAW decode override.
- Export all Named Develop Versions or mark a Default version for export, with faster JPEG XL high-resolution decoding and direct EXIF/technical metadata reads.
- Expanded local MCP automation with folder browsing plus gated Planning, Auto Draft, Ingest, and Export tools, native review views, and hardened path authorization and cancellation.
- Organize now defaults startup to Organize while safely pre-selecting your last edited/reviewed photo, adds Show in Sidebar to tab context menus, and speeds up sidebar subfolder refreshes.
- Updated bundled FFmpeg to 9.1 ("Gauss") with Whisper 9.1 JSON support, retuned Auto Draft face highlight protection, and fixed broad Develop, Compare, Export, Backup, C2PA, XMP, and MCP issues.

### Changes since 3.0.0-beta.12

- Develop masking, highlight recovery & versioned export (#153, #154, #155, #156): adds per-image RAW decode override, collapsible Luminance Range controls, Default version and All Versions export modes, smoother odds-accumulated brush/eraser strokes, improved mask overlay previews, and fixed low-feather luminance mask pixelation; fixes Metal `smoothstep` edge ordering UB in `stampBrush`, feathered luminance-mask overlay texture/UV handling for muted, multi-mask, and cropped views, `flushActiveDevelopVersion` export backup gating, empty active Named Version export inheritance, `adoptPromotedPrimaryCameraRaw` XMP baseline advancement after "Make Main Edit…", linked masks, redaction materialization, overlay cleanup, and Develop slider flush on photo/layer switch.
- JPEG XL performance, Organize startup & sidebar navigation (#155, #156): speeds up JPEG XL high-resolution decoding and EXIF/technical metadata reads (`TechnicalMetadata.fromImageIO`); defaults app startup to Organize while safely pre-selecting the last edited/reviewed image; adds "Show in Sidebar" to Organize tab context menus and speeds up subfolder discovery/refresh; fixes trailing-slash URL cache/expansion desynchronization, stale parent refresh on explicit reveal, collapsed-sidebar reveal timing, and revealing secondary export subfolders when primary exports beside originals.
- Expanded MCP automation & review workflows (#154, #155): adds folder content browsing (`list_folder_contents`), Planning CRUD/suggestions, read-only Auto Draft previews, Ingest preflight/planning, and Export planning/settings alongside native Settings approval views; hardens output-directory symlink/alias checks and default `customSubfolderName` sanitization, HDR Gain Map export folder naming (`Edited_JPEG_HDR_Gain_Map`), `MissionPlanStore` external-change serialization, full 17-field `create_mission` idempotency checks, `open_*_review` linked-operation handling, cooperative cancellation and operation finalization, off-main-thread Ingest EXIF/ledger work, MCP team library durability, and socket/schema cleanup.
- Bundled FFmpeg 9.1, Auto Draft & stability fixes (#154): updates bundled FFmpeg to 9.1 ("Gauss") with Whisper 9.1 JSON word-detail support, retunes Auto Draft face highlight guard and bright-wall ceiling for the deferred exposure shoulder, and fixes Compare, Export, Video, Backup, slider, shortcut, hover cursor, C2PA PKCS#12 import, XMP GPS/linked-AI parsing, and bookmark retention issues.

## 3.0.0-beta.12 — 2026-12-24

This twelfth public beta continues 3.0 testing. See [known limitations](docs/limitations-3.0.md). Back up application data and test with copies of photos: this beta replaces the stable app and shares its data locations, and older versions may not understand data written by 3.0.

### Highlights

- Develop multi-select Global editing, live GPU-snapshot color-matching comparison without slider drag lag, aspect-fitted Develop filmstrip thumbnails, unified Metadata and Develop template import/export with bundle support, and Develop templates defaulting crop off.
- Optional proportional-rows layout in Organize alongside responsive swatch/border color labels, compact stars, hide-filename mode, and closing any Organize tab (opening a fresh empty tab when the last closes).
- Upgraded Image Analysis with enhanced annotations and region close-ups, faster Level Sweep, dual-image Compare mode with matched loupe framing, and OpenStreetMap Web Mercator projection and location-privacy fixes in PDF and JPEG exports.
- Editable, draggable Planning Quick Mission Presets, a renamed Location inspector with inline place search and unified coordinate parsing, a dedicated Known People window, upgraded Team library editing with multi-team export/import and expanded MCP tools, and matching Import metadata fields to the Organize metadata sidebar.
- Improved FTP Upload render visibility with Render All and policy-safe variable processing on by default, bundled Silero VAD with a 25s Whisper queue and Developer ID runtime seal, and broad stability, Metal rendering, privacy, and concurrency fixes.

### Changes since 3.0.0-beta.11

- Develop multi-select, comparison, filmstrip & templates (#151, #152): adds multi-select Global editing and live color-matching comparison with direct Metal snapshots (eliminating slider drag lag and keeping comparison rendering modes consistent when switching panes), aspect-fitted Develop filmstrip thumbnails with clipped-tile badges and rotation refresh, unified Metadata and Develop template settings with bundle import/export and palette shortcut (`⌘,`), and Develop templates defaulting crop off; fixes multi-select undo/redo pre-persistence overwrites, single-channel HSL reset preservation, concurrent persistence and paste anchor sync, `MetalEditPipeline.updateParams` preserving `sourceSize`/`drawableSize` for Metal Scopes, live snapshot mask-overlay stripping, `⌘D` watermark/layer-order/crop preservation, Develop brush `X` shortcut/erase persistence, and coalesced undo `historyRevision`.
- Organize grid, tabs & Full Screen (#149, #151, #152): adds an optional proportional-rows layout mode plus responsive swatch, color border, compact star, and hide-filename display options; allows closing any Organize tab (opening an empty tab when the last closes) with background read-task cancellation and preserved sidebar favorite checks; fixes `NSCollectionView` bounds guards during snapshot throttling, prepared off-screen cell display-option refreshes, cell-reuse badge resets, split-divider cursor cleanup, redundant `closeFullScreen()` cache clearing, and Full Screen arrow-key focus after dismissing `FaceNamePopover`.
- Image Analysis & report export (#149, #151, #152): upgrades annotations, region close-ups, Level Sweep responsiveness, and dual-image Compare mode with matched forensic loupe framing; fixes an infinite loop/OOM in PDF flowing text on long whitespace-free tokens, Web Mercator latitude projection for OpenStreetMap PDF and JPEG exports, location-privacy redaction when `includeLocationCoordinates` is off, `includeSelectedEvidenceCrop` enforcement, curved arrow preservation on copy/paste, small zoomed-in region close-ups, developed-crop ellipse outlines, read-only text responder shortcut handling, and comparison-pane annotation sync and true source-pixel coordinates.
- Planning, Import, Location, Teams, Known People & MCP (#149, #152): makes Planning Quick Mission Presets editable and draggable with DST-safe wall-clock durations and pre-load merge persistence; matches Import IPTC metadata fields and structured sections to the Organize metadata sidebar's visibility and order while fixing missing `urgency` export and `scanSource` error recovery; renames GPS to Location with inline search, debounced cancellable autocomplete, selection-change cancellation, and hardened `CoordinateParser` (`-0°` DMS/DDM signs, hemisphere validation, anchored matching); opens Known People in a dedicated window with live external refresh and thumbnail updates; upgrades Teams editing with autosave self-refresh protection, tombstone-safe re-import, non-destructive disk refresh, multi-team bundle export/import, and expanded MCP team tools (including iCloud `expectedRevision` retry after approval, local incremental face-link preservation, and hardened review-queue writes).
- Upload, Deliver & Whisper transcription (#150, #152): improves FTP Upload render visibility, adds Render All, and defaults variable processing on while routing writes through `DescriptiveMetadataWriteBoundary` (preserving C2PA originals, supporting RAW sidecars, comparing GPS place resolutions against unresolved metadata, and passing `{initials}` and list fields); hardens Deliver with paired-JPEG redaction prompts across all actions, sorted/filtered `Selected` scope, folder-load scope selection, and hidden-selection shortcut suppression; bundles Silero VAD, increases the FFmpeg Whisper queue to 25s, and re-seals `whisper-runtime.json` after Developer ID export.

## 3.0.0-beta.11 — 2026-12-22

This eleventh public beta continues 3.0 testing. See [known limitations](docs/limitations-3.0.md). Back up application data and test with copies of photos: this beta replaces the stable app and shares its data locations, and older versions may not understand data written by 3.0.

### Highlights

- Pop-out detached scope windows for Develop and Analysis, plus redesigned stacked scope cards and selection mini-scopes in Analysis.
- Journalist planning-to-ingest workflow with multi-tab imports, live mission links, multiple contacts per planned shoot, clip-edge resize cursors, and an Ingest This Shoot menu action.
- Import variable processing and simplified multi-source and backup ingest, with hardened preflight backup security scopes and physical-device eject safety.
- Faster Full Screen edited RAW previews with cached zoomed hi-res A/B comparisons, Develop-matched hold-D (mute edits while keeping crop) and hold-M (Before) previews, and pixel-aligned 1:1 Metal rendering.
- Develop crop resize cursors with proportional aspect-ratio buttons, a compact Organize filter bar with Always Show Sub-folders and empty-folder suggestions, collapsible Technical Metadata, XMP/IPTC description conflict comparison, and reorganized Metadata, Keywords, and Structured Person Shown settings with category search and bulk-add.

### Changes since 3.0.0-beta.10

- Detached scope windows & Analysis scopes (#144, #146): adds pop-out detached scope windows for Develop and Analysis with lifecycle and Metal occlusion fixes, redesigns Analysis scopes with stacked cards and selection mini-scopes, and eliminates initial CPU double-renders.
- Journalist Planning-to-Ingest workflow (#144, #145, #146, #148): adds multi-tab imports with live mission links, multiple contact people per planned shoot, clip-edge resize cursors, an `Ingest This Shoot` context menu action, GPS map/calendar/persistence polish, collapsible prioritized people past 20 behind `Show more`, category-clean mission keyword sync (applying prioritized people categories when tagging photos), and fixes for inline contact/people editing, undo restoration, and bookmark resolution.
- Import variables, multi-source & backup safety (#146, #147, #148): adds import variable processing (`{field:...}`, `{gps:...}`, `{dateCreated}`, `{voiceMemoTranscript}`), simplifies multi-source and backup ingest, acquires backup security scopes before preflight collision checks, hardens `EjectableVolume.resolve` to fail closed and exclude entire physical USB devices holding destinations or backups, scopes cross-source duplicates and Sony voice-memo anchors per source bucket, includes additional backups in copy verification, and preserves unmounted external backup bookmarks across launches.
- Full Screen speed, A/B holds & Metal pixel alignment (#147, #148): caches zoomed full-screen hi-res variants and warms counterparts sequentially; matches Develop's hold-`D` (crop-only mute via fast zero-copy `CGImage.cropping`) and hold-`M` (original Before) previews with reliable window/local `.keyUp` release; speeds up edited RAW previews with a 1280 px bilinear `CIRAWFilter` draft pass, Retina-matched `scaleFactor` threshold (`1.06×`), coalesced in-flight edited renders across `D`/`M` holds, and immediate edited preview restore on release; fixes the missing `+ 0.5` texel-center offset in `EditAdjustments.metal` and `MaskOverlay.metal`, half-pixel vertical crop rounding in `fastAxisAlignedCrop`, cropped zero-origin integer bounds in preview downscaling, and zoomed redaction-placeholder fallback delivery.
- Develop crop, Organize, Metadata & Settings polish (#144, #146, #147, #148): adds Develop crop resize cursors (including aligned corner-adjacent crescents and toolbar hover suppression) and per-ratio aspect buttons with proportional icons; introduces a compact Organize filter bar and redesigned filter popover, `Always Show Sub-folders`, and empty-folder sub-folder suggestions routed through editor commit; adds collapsible Technical Metadata down to essentials, XMP/IPTC description conflict highlighting and full comparison sheet (with deferred diff computation), conflict recovery discard without backup export, and reorganized Metadata, Keywords, and Structured Person Shown settings with category search, bulk-add, and drag-reorder fixes.

## 3.0.0-beta.10 — 2026-12-20

This tenth public beta continues 3.0 testing. See [known limitations](docs/limitations-3.0.md). Back up application data and test with copies of photos: this beta replaces the stable app and shares its data locations, and older versions may not understand data written by 3.0.

### Highlights

- Metadata panel and Mission Planning keyword/person chips now wrap and truncate cleanly inside the sidebar instead of overflowing on long entries.
- Faster multi-split pane switching in Organize with instant active-pane selection highlights, a shared filter/sort toolbar, warm face and technical metadata caches, and debounced session persistence.
- Develop sidebar scopes (Waveform, RGB Parade, Vectorscope, Chromaticity) are now individually collapsible to skip hidden render work and drag-reorderable with persisted order.
- Image Analysis streamlines the top toolbar, eliminates system beeps when holding Space to pan, adds middle-mouse drag panning, allows dragging a scope selection in any mode, and renders annotations, scope regions, and crosshairs at full Retina vector resolution at any zoom level.

### Changes since 3.0.0-beta.9

- Metadata panel & Mission Planning chip overflow: constrains `FlowLayout` and `MissionFlowChipLayout` subviews to the proposed sidebar width, omits trailing spacing from reported width, adds single-line tail truncation with full-text tooltips on keyword and person chips, caps the partial-keyword promotion popover width to `320pt`, and clips the metadata inspector column.
- Faster multi-split pane switching: moves the Organize filter/sort/search toolbar out of per-pane `BrowserView` into `ContentView` so switching split panes does not rebuild `NSToolbar` items; flips `ThumbnailCollectionView.isActivePane` synchronously on pointer/keyboard activation so selection borders update on frame 0; adds a bounded warm folder cache in `FaceRecognitionViewModel` (with silent background reconciliation and scan/deletion/close invalidation) and retains `technicalMetadataCache` entries for open split folders; isolates face-count observation to the active pane overlay; and debounces `BrowserPanesModel` session persistence on pane activation.
- Collapsible & reorderable Develop scopes: replaces the top scope toggle pill bar in `DevelopMultiScopeView` with individually collapsible scope cards (`Waveform`, `RGB Parade`, `Vectorscope`, `Chromaticity`) that skip render work when collapsed, and adds drag-and-drop reordering persisted via `UserDefaultsKeys.developSidebarScopeOrder`.
- Image Analysis polish & Retina overlays: streamlines the top control bar (left-aligned `Pixel Analysis / OSINT` picker, compact `View` label, hidden redundant `Channel` and `Scopes` headers, icon-only Export menu), consumes Space key events to prevent system beeps while panning, adds middle-mouse drag panning, allows dragging a Pixel Analysis scope region directly from `Full Image` mode (auto-switching to `Selection`), and moves `AnalysisAnnotationOverlay`, `ScopeRegionOverlay`, and `PixelInspectionCrosshairLayer` into unscaled viewport coordinates for crisp vector rendering at any zoom level.
- Thumbnail & preview caching reliability: clears stale `CGImage` address entries from `RedactionPlaceholderTracking` when a tracked render completes cleanly so reused heap addresses never skip edited thumbnail or full-screen cache insertion.

## 3.0.0-beta.9 — 2026-12-20

This ninth public beta continues 3.0 testing. See [known limitations](docs/limitations-3.0.md). Back up application data and test with copies of photos: this beta replaces the stable app and shares its data locations, and older versions may not understand data written by 3.0.

### Highlights

- New 6-tab primary workspace navigation (Planning, Organize, Develop, Review, Deliver, and Analysis) with unified transitions and a dedicated Deliver queue for exporting and uploading selected, rated, or all visible photos.
- Personal Mission Planning calendar and NLE-style timeline: schedule shoots with drag/resize, magnetic snapping, rolling-edit seams, pre-programmed IPTC metadata, prioritized Person Shown suggestions, and live clip title updates when editing Headline.
- Two-column mission-aware Import suggests matching planned missions from card capture dates and times, populates metadata and Person Shown priority chips, and links optional sports rosters to ingested shoot folders.
- Develop adds multi-scope live rendering in the sidebar and fixes thin white borders when saving cropped images to JPEG.
- Faster Browser selection and folder switching, hold D in Full Screen to temporarily preview unedited photos, reliable rapid-navigation HQ loading with a subtle loading pill, fixed browser tab drag-to-split gestures, and a compact face bar that avoids layout shifts.
- Review Fix and Fix Next scroll to and focus the target metadata field, EXIF Artist is used as a creator fallback when XMP Creator and IPTC By-line are absent, and same-photo reloads safely preserve XMP, Camera Raw, and external edit baselines.

### Changes since 3.0.0-beta.8

- Primary workspace navigation & Deliver workspace: adds Planning, Deliver, and Analysis to the 6-tab toolbar switcher (`Planning`, `Organize`, `Develop`, `Review`, `Deliver`, `Analysis`) with unified workspace transitions that preserve hidden sidebars and avoid redundant flush passes; the Deliver workspace lets you filter by Selected, Rated ★+, or All visible photos, inspect headline/description readiness, and launch Advanced Export, Render Edited, Save As JPEG/PNG, Render & Sign, or FTP upload without clobbering your Organize selection.
- Personal Mission Planning calendar & timeline: adds an NLE-style multi-day timeline with drag-to-create, drag/resize, magnetic snapping, live rolling-edit seams, clip context menus (duplicate, shift day, color, link to folder), Backspace deletion (safely suppressed while editing text or date pickers), pre-programmed IPTC metadata, prioritized Person Shown lists, private shoot notes/contacts, and automatic clip title sync when editing Headline or applying a Metadata Template; hardens `MissionPlanStore` against startup load/save races, corrupt JSON overwrites, DST transitions, and non-finite GPS inputs.
- Mission-aware two-column Import: matches memory card date groups against planned missions using local-reanchored EXIF capture timestamps and date keys, safely sanitizes date-sorted and flat mission folder names, attaches mission context and match rosters only to folders with copied files, and surfaces prioritized mission people in the Metadata panel and Caption autocomplete.
- Browser, Full Screen & Face Bar improvements: speeds up selection and folder switching, keeps the browser tab bar visible, fixes browser tab drag-to-split gesture conflicts and stale geometry frames, centers dragged photo thumbnails on the cursor with preserved aspect ratio, desaturates selection borders in inactive split panes, opens files in their default app, makes Settings resizable (and full-screen safe), adds hold-D edit disable and persisted overlay visibility in Full Screen with halved scroll-wheel zoom speed and reliable rapid-navigation HQ loading, keeps the compact face bar visible on empty folders, skips missing files during face rescan writes, and groups the jersey review queue by photo.
- Develop, Metadata & Review reliability: adds live multi-scope rendering in the Develop sidebar, fixes thin white borders on cropped JPEG exports, preserves XMP, source, and Camera Raw baselines across same-photo reloads and embedded saves, falls back to EXIF Artist when XMP Creator and IPTC By-line are absent, scrolls to and focuses the target metadata field from Review Fix and Fix Next actions, routes mission person chips safely through load-deferred picks, caches hot-path `DateFormatter`s and regexes thread-safely, clears full-screen deletion targets on cancel/exit, and auto-selects Move to Trash in photo deletion alerts.

## 3.0.0-beta.8 — 2026-12-19

This eighth public beta continues 3.0 testing. See [known limitations](docs/limitations-3.0.md). Back up application data and test with copies of photos: this beta replaces the stable app and shares its data locations, and older versions may not understand data written by 3.0.

### Highlights

- Significantly faster Browser scrolling, Full Screen entry/dismissal, and Develop switching via background Metal shader prewarming, persistent Develop Metal pipelines, directional RAW texture caching, and prioritized thumbnail decoding.
- Auto Draft now has a remappable keyboard shortcut (⇧⌘A by default), appears in the Activity Monitor with live progress and cancellation, prioritizes prominent faces over bright background lights when solving exposure, and corrects cool/magenta casts more cleanly; face scans with jersey detection show "Face & Jersey Scan".
- Full-screen preview respects the MacBook notch and menu bar in native macOS Full Screen, reliably renders edited RAWs with clear loading progress indicators, and skips unnecessary re-decodes.
- Naming or deleting face groups immediately alongside Apply no longer collides on folder/photo metadata reservations.
- Develop clears recycled Metal drawables in the Core Image fallback, removes the duplicate chevron on the version menu, and fixes aspect-ratio crop sizing on non-RAW and precached RAW photos.
- Subfolders inside Favorites can now be added directly to Favorites from their context menu.

### Changes since 3.0.0-beta.7

- Browser, Full Screen, and Develop performance: prewarms Develop and Scope Metal shaders off the main thread at launch, reuses the Develop Metal pipeline across Browser ↔ Develop switches, parks outgoing screen-resolution RAW textures for instant back-navigation, overlaps RAW demosaicing with embedded preview upload, prioritizes visible grid thumbnails over prefetch work, isolates browser overlays/zoom slider from grid invalidation, and skips redundant off-screen cell reloads while keeping prepared cells in sync.
- Full-screen preview reliability and notch handling: in native macOS Full Screen on notched displays (or with a persistent menu bar), the preview window stays below the notch/menu bar so photos and top HUD badges are never clipped; edited RAW full-screen loads avoid premature discard on slight crop/border trims and surface clear "Rendering edits…" / "Loading original…" progress indicators without obscuring already-edited thumbnails; dismissal hides the panel immediately before tearing down SwiftUI state.
- Activity Monitor & Auto Draft improvements: Auto Draft adds a remappable keyboard shortcut (`⇧⌘A` by default) and reports live batch progress, per-pane cancellation, and completed/cancelled history entries in the Activity Monitor; prominent portrait faces now take exposure priority over isolated bright background lights while keeping skin highlight protection intact, and white balance removes double-damping so strong cool/magenta casts correct more cleanly; face scans that include jersey number detection now display "Scanning faces & jerseys" / "Face & Jersey Scan".
- Face recognition lock serialization: serializes face-data loads, saves, and reserved face/photo deletions with Person Shown metadata writes so naming, applying, and deleting face groups back-to-back no longer contend on folder/photo reservations.
- Develop & Sidebar polish: clears recycled Metal drawables in Develop's Core Image fallback during fast portrait/landscape switching, removes the duplicate leading chevron on the Develop version selector menu, fixes crop aspect-ratio calculations and initial Metal parameter updates for non-RAW and precached RAW images, and adds "Add to Favorites" to the context menu for subfolders under Favorites.

## 3.0.0-beta.7 — 2026-12-18

This seventh public beta continues 3.0 testing. See [known limitations](docs/limitations-3.0.md). Back up application data and test with copies of photos: this beta replaces the stable app and shares its data locations, and older versions may not understand data written by 3.0.

### Highlights

- Keyboard Shortcuts window (Photo Agent › Keyboard Shortcuts…, ⌥⌘K) with a live layout-aware on-screen keyboard, two shortcuts per command, and importable/exportable presets (.apkeys).
- Auto Draft in Develop and Browser for automatic face-aware exposure, tone, contrast, skin-tone white balance and colour balancing, with background batch queuing.
- Import can automatically run Auto Draft and/or trigger a folder face scan right after copying photos.
- Live face group editing during scans: name, merge, and organize face groups while a scan is still running, with faster face scans and larger expanded face previews.
- Browser tabs, split panes and open folders are saved and restored across launches; PSD and PSB files can be browsed and previewed, and full-screen preview plays videos with transport and J/K/L/M controls.
- Full-screen preview stays in the active macOS Full Screen Space and restores keyboard focus cleanly; Match Setup supports creating teams inline with a .txt roster format guide.
- Performance, rendering and security hardening across Metal caching, offscreen crops/watermarks, iCloud sync, XMP atomicity, archive extraction, FTP, C2PA and web downloads.

### Changes since 3.0.0-beta.6

- Keyboard Shortcuts window (Photo Agent › Keyboard Shortcuts…, ⌥⌘K): an on-screen keyboard that follows your keyboard layout (Ø, Æ and Å on a Norwegian keyboard, ISO or ANSI shape) and colours each key by what it does. Click or hold ⌘ ⌥ ⌃ ⇧ to see that layer, and click a key to see all 16 modifier combinations, including the keys macOS, text entry and workspace gestures keep for themselves. Search commands by name or by key ("render", "cmd s"), click a Shortcut or Alternate field and press keys to record, or drag a command onto a key. Every command can now have two shortcuts; the menu shows the first. F1–F12, arrows with ⌘⌥ or ⌃⌥, Page Up/Down, Home/End and punctuation keys can now be assigned.
- Keyboard presets: save your shortcuts under a name, switch between them and the built-in Photo Agent, Photo Mechanic-like and Bridge-like presets, and export, share or import them as `.apkeys` files (or drop one on the window). A "Modified" badge shows unsaved changes. Shortcuts customised in an earlier version become a preset named "Custom".
- Photo Agent preset: Red label now uses 6 and ⌘1, so bare S is free to assign. A customised profile that gave a command more than two keys keeps its menu (⌘) key and one other.
- Auto Draft: automatically estimates balanced exposure, tone curve, highlights/shadows, contrast, blacks, white balance (including face-guided vectorscope skin-tone tint balancing) and saturation in Develop or across selected photos in the Browser via a background batch queue that supports appending more photos while running.
- Post-import automation: Import now offers optional Auto Draft and automatic folder face scanning after an import completes; when both are enabled, face scanning waits until Auto Draft finishes.
- Live face group editing and faster scans: face groups can be renamed, merged, split and linked to Known People while a folder scan is in progress without losing edits at scan completion, alongside faster face detection, CoreML embedding extraction, and larger face previews in Expanded Face Management.
- Browser session restore: nested browser tabs, split panes, split ratios, active panes and open folders are saved across launches with security-scoped bookmarks; hidden background tabs load on demand, and unmounted volumes are preserved safely.
- PSD/PSB browsing and full-screen video playback: Photoshop PSD and PSB documents appear as view-only media in "All media files" folder views with composite previews and QuickLook fallback; full-screen preview plays videos via AVFoundation with transport controls, J/K/L/M playback shortcuts and frame stepping.
- Full-screen preview and Match Setup: full-screen image preview stays on the active macOS Full Screen Space without Space-switching glitches and restores keyboard focus cleanly when dismissed; Match Setup adds inline team creation and a `.txt` roster format guide (including UTF-8 BOM handling).
- Develop and Browser reliability: switching folders while in Develop no longer stalls on "Preview loading…", Auto Draft sidecar updates write atomically without clobbering concurrent metadata or Develop edits, pressing ⌘W on the main window warns before closing while background work is still running, and app menu commands stay compatible with Xcode 26 builds.
- Performance and security hardening: faster Metal pipeline caching, offscreen crop/white-balance/watermark accuracy, JXL colour signaling, reduced SwiftUI hover/resize invalidations, and stricter archive extraction, symlink containment, FTP, C2PA/DNG signing, web-download, iCloud sync and XMP/export integrity checks.

## 3.0.0-beta.6 — 2026-11-19

This sixth public beta continues 3.0 testing. See [known limitations](docs/limitations-3.0.md). Back up application data and test with copies of photos: this beta replaces the stable app and shares its data locations, and older versions may not understand data written by 3.0.

### Highlights

- The sidebar's Open Folders list is replaced by a Bridge-style Locations browser: your home folder and every mounted volume, with eject buttons.
- Known People with iCloud sync: a Mac setting up face recognition, or clearing a replaced library, no longer resets the shared library on your other Macs, and a replaced library is picked up right away.
- Templates deleted on one Mac no longer come back when another Mac turns iCloud sync on again.
- Browser tabs from the keyboard (⌥⌘T, ⌥⌘N / ⌥⌘B, ⌘W closes the active tab), and the grid keeps its scroll position when panes split or merge.
- Develop (experimental): AI masks can use Segment Anything 2.1 instead of Apple Vision, can be extended or trimmed with Add and Subtract clicks, and SAM previews its selection as you drag; AI mask sliders and brush painting are smooth again.
- Metadata panel: Creator Contact Information and the Location groups can be hidden, Rights Usage Terms is multi-line, and multi-line fields can be resized.
- Export can write everything to one Specific Folder, scopes match the preview's HDR or SDR output, and Image Analysis reads capture and GPS times correctly for its Sun and timeline checks.
- Damaged or hostile archives are refused before they can fill the disk.
- Fixes for edited renders coming out rotated after a straightened watermarked export, and crashes on invalid Develop values, crafted templates or rename presets, a folder changing as you leave it, or browsing quickly through full-screen previews.

### Changes since 3.0.0-beta.5

- Export: a new Specific Folder export location writes every export into one folder you choose once, wherever the photos are (like Lightroom's "Specific folder"). Set it in Settings → Locations → Export Location, or from the Destination control in the export dialog. If the folder is missing or has been moved to the Trash, the export asks for a new one. It applies to Export, Save As, Render and Sign, the two-format folder export and Develop's exports.
- Export to a folder: when a RAW+JPEG pair or several export configurations write the same file name, the numbered copies now come out in the same order every time.
- Image Analysis: capture and GPS times are now read with their time zone, so geotagged photos no longer get a false "no GPS timestamp" finding and the Sun position check works. Coordinate entry accepts more formats (`N 40° W 74°`, decimal commas), days near the poles no longer break the Sun calculation or the PDF report, and map figures in the PDF and JPEG stay north-up with true bearings. Annotations keep their size on screen at any zoom, with a zoom readout, Fit and ⌘0. Closing during an export, pasting into a loading photo and deleting notes or timed observations now ask first or are refused.
- Fixes crashes from crafted or damaged input: a template with a huge `{seq:N}` width, rename presets whose numbers overflow, an extreme typed coordinate, and repeated face IDs in a copied folder's face data. Template fields that reference each other in a loop and very deeply nested structured-keyword files are now limited instead of hanging or crashing, and watermark PNGs larger than 8192 pixels are scaled down instead of failing.
- Scopes now match the preview: in SDR, the waveform and parade roll highlights off the way the preview does, and in HDR the vectorscope and chromaticity scope plot out-of-sRGB and bright colours where they are instead of clipping them.
- Sidebar: the Open Folders list is replaced by a Locations folder browser, like Bridge's Folders panel: your home folder and every mounted volume (internal, external, memory cards, network), updated as volumes come and go. Opening a folder from anywhere (the Open dialog, Open Recent, a drop, an import) expands the tree to it and scrolls it into view. Removable and network volumes have an Eject button, and any folder can be added to Favorites from its right-click menu. Favorites are unchanged.
- Import: Eject after an import now ejects every volume on the camera or USB card reader (all card slots), not only the one you imported from; the button names them all. The import destination and backup drives are never ejected.
- Known People with iCloud sync: when another Mac replaces the shared library, this Mac now switches to it right away instead of after a relaunch. Editing a person (name, samples, merge, thumbnail) now starts from the stored record, so face samples that just arrived from another Mac are kept.
- Templates with iCloud sync: a template deleted on one Mac no longer comes back when another Mac turns sync on again, and one deleted while sync was off is removed from iCloud too. A template restored from the Trash still shows.
- The thumbnail grid keeps its scroll position when it is rebuilt: splitting into panes, closing the last extra pane, moving tabs or leaving Develop.
- Develop (experimental): AI masks can now use Meta's Segment Anything 2.1 instead of Apple Vision, to compare the two. Download the model (about 94 MB) in Settings → Develop Sliders → AI Mask Engine; the AI mask panel then shows a Vision / SAM 2.1 switch, and Select Again regenerates a mask with the other engine. SAM can select any object you click, including background objects Vision skips, such as a parked car or a sign.
- Export and Compare: after exporting a straightened, cropped photo with a watermark (or comparing one in Develop), later edited renders until you quit the app could come out rotated around that photo's crop centre. Each render now starts from a clean state.
- Fixes a crash when opening or exporting a photo whose sidecar or embedded Develop settings contain an invalid number (such as `inf` or an out-of-range crop); such values are now ignored or limited to a usable range.
- Importing a keyword-list (.klists), Known People or Image Analysis project archive now checks its contents first: a damaged or hostile archive that would unpack to far more data or files than it should (or more than the free disk space) is refused with an explanation instead of filling the disk, and cancelling an import stops the unpacking.
- Known People with iCloud sync: a Mac setting up face recognition for the first time could reset the shared iCloud library (after backing it up locally), which removed everyone's people on every Mac. It now keeps the shared library. Clearing a library that was replaced earlier no longer stops sync on your other Macs.
- With several browser tabs or split panes, dragging photos from a second pane onto a sidebar folder now removes them from that pane right away, and closing the tab you're editing a caption in saves or asks about the unsaved edit first.
- Watermarks stored in iCloud Drive that haven't downloaded yet are now fetched instead of showing as missing.
- Browser tabs from the keyboard: View ▸ Tabs adds New Tab (⌥⌘T), Show Next / Previous Tab (⌥⌘N / ⌥⌘B) and Close Tab, and ⌘W now closes the active tab instead of the whole window while the browser has more than one pane. The shortcuts can be changed in Settings → Shortcuts.
- Dropping a folder from Finder onto a browser pane opens it in that pane (it used to open in whichever pane was active). Errors from sidebar folder actions (new, rename, move, trash) now show in the pane you're looking at instead of the first tab, and moving a folder into its own subfolder is refused with a clear message.
- Unpacking a very large Image Analysis project no longer spends much of its time re-measuring the files it has already unpacked.
- Known People with iCloud sync: clearing a replaced library while iCloud had offloaded its sync state to the cloud could still remove the whole library and stop sync on your other Macs. It now keeps the shared library, and offloaded people are removed instead of coming back later.
- Fixes a rare crash when a watched folder changed just as you left it.
- Develop: painting a brush mask no longer stutters while the preview is busy.
- Scopes on very tall panoramas no longer use hundreds of megabytes of memory on every update.
- Browser tabs: closing a tab while its unsaved caption prompt was open, then opening a new tab, could close the new tab instead; a folder dropped on a tab that closed meanwhile could open in another tab. Both now act only on the original tab.
- Develop: dragging an AI mask's black point, white point or blur sliders is smooth again; the refinement now runs on the GPU instead of re-reading the mask on every step. The result looks the same.
- Develop: the first slider moves after switching to the next photo no longer wait for the neighbouring RAW files to finish loading in the background.
- With two tabs on the same folder, dragging photos from the visible one onto a sidebar folder now moves them through the tab you dragged from, and a cancelled move reports in the pane you're looking at.
- Scopes: each scope frame now carries its own settings, so a fast redraw can no longer pick up the next frame's while the GPU is still drawing.
- Develop (experimental): a selected AI mask has Add and Subtract buttons, so a selection that caught only part of an object can be extended or trimmed. The mode stays on between clicks until Done or Esc; Shift-click adds and Option-click subtracts in any mode. Each click is one undo step, and the clicked points are shown as green + and red − markers. SAM uses all the points together; Vision and Face add or remove the object or face under each click. The points are saved with the mask, so it can still be refined after reopening or rotating the photo. Masks made before this beta have no saved points; use Select Again on them.
- Develop (experimental): with SAM, pressing and dragging over the photo previews the selection under the pointer, and releasing keeps it. A Size choice (Auto, Small, Medium, Large) picks between SAM's nested proposals and regenerates the selected mask from its points. Clicks after the first one in a photo are faster.
- Metadata panel: Creator Contact Information, Location Created and Location Shown can be hidden in Settings → Metadata Fields. They now start hidden; Show All brings them back. The "Edit creators individually" editor is removed; separate creators with semicolons in the Creator field.
- Rights Usage Terms is now a multi-line field in the Metadata panel and on the Import screen (Shift-Return adds a line).
- Multi-line metadata fields: the caret and typed text now line up with the placeholder, and a grip in the bottom-right corner resizes the field. Each field remembers its height; double-click the grip to reset it.
- Fixes a crash that could happen while loading full-screen or embedded RAW previews, for example when browsing quickly.

## 3.0.0-beta.5 — 2026-10-30

This fifth public beta continues 3.0 testing. See [known limitations](docs/limitations-3.0.md). Back up application data and test with copies of photos: this beta replaces the stable app and shares its data locations, and older versions may not understand data written by 3.0.

### Highlights

- Adobe Bridge-style browser layout: drag a tab onto the edge of any pane to split it (up to eight panes), or onto another tab bar to group it.
- An info button next to the image count explains every thumbnail icon; metadata not written yet now shows a yellow pencil.
- Develop: Export All Versions writes one file per named version, and every version action lives in one menu.
- Batch exports render two photos at a time on Macs with 16 GB or more, without holding up thumbnails and previews.
- Develop backups of unsaved edits remember their photo, survive a save failure, and are retired once a newer edit is saved; Develop no longer reloads after its own saves.
- Anonymizer: wide blurs are no longer capped at 512 pixels, so full-resolution exports blur as much as the preview, and render faster.
- Crash fixes for Duplicate, face and text detection, signing keys and out-of-range anonymizer seeds.

### Changes since 3.0.0-beta.4

- An info button next to the browser's image count explains the thumbnail icons (Content Credentials, Develop edits, metadata not written yet, cropped, HDR, voice memo, rating, colour label, iCloud download). Metadata that is saved but not yet written now shows a yellow pencil instead of a yellow dot.
- Browser layout works like Adobe Bridge: drag a pane's tab onto the edge of any pane to split it (side by side or top and bottom, as many splits as you like, up to eight panes), or onto another tab bar to make it a tab there; drag tabs within a bar to reorder them. The Layout menu adds New Tab, Split Right, Split Down, Merge All into Tabs and Single Pane. In split view the sidebar marks the active pane's folder with a solid highlight and the folders shown in the other panes with a split icon.
- Browser layout fixes: dragging a split divider no longer redraws the whole window on every frame; tabs hidden behind another tab no longer rescan network folders every 30 seconds (they catch up when you bring them forward); adding the first tab or closing the last extra one keeps the grid's scroll position; drop targets keep working after the first split.
- Develop: after leaving a photo whose Develop save failed and coming back to it, a new adjustment no longer replaces the backup of the earlier unsaved edit, and Try Again refuses instead of saving over it (use Review). An anonymizer seed from another tool that is out of range no longer crashes the app, and a global anonymizer no longer reallocates its full-size work textures on every slider move.
- Develop no longer reloads the photo after its own saves (which briefly ignored slider moves); another app's change to the sidecar or the file still reloads it. A Develop backup from an earlier session is no longer offered once you save a newer edit of that photo; it is deleted at the next launch.
- Develop: a backup of an unsaved edit now remembers which photo it was made for. If a different photo later has the same name, the restore banner warns that the backup may belong to another photo (you can still restore it).
- Anonymizer: wide blurs (large Blur values and Frosted Glass on high-resolution exports) are no longer capped at 512 pixels, so a full-resolution export blurs as much as its preview, and they render much faster.
- Develop: every version action (switch, Compare With, Export All Versions) now lives in the one version menu. **Export All Versions** writes one file per named version, each with the photo's redactions, with the version name in the filename.
- Save As and export-folder batches render two photos at a time on Macs with 16 GB or more, on their own GPU lane, so grid thumbnails and previews no longer wait behind a running export. RAW+JPEG pairs that export to the same name still finish in order.
- Fixes a crash when a folder refreshed while Duplicate was still copying, a possible crash in face and text detection when a Vision request failed, and a crash reading a signing key whose file ends right after its END line. Large face scans save their progress less often, so they no longer slow down as the scan grows.

## 3.0.0-beta.4 — 2026-10-29

This fourth public beta continues 3.0 testing. See [known limitations](docs/limitations-3.0.md). Back up application data and test with copies of photos: this beta replaces the stable app and shares its data locations, and older versions may not understand data written by 3.0.

### Highlights

- The Anonymizer now has the full Redact Anonymizer controls on the Global layer and every mask: distortion, blur and mosaic layers with their own sliders, square, triangle or hexagon cells, cell and colour noise, desaturate, blur after mosaic, frosted glass and a random seed.
- Failed saves are no longer silent: metadata, Develop, rename, Teams, watermark and Reset All Edits failures name the photo and say what happened and what to do.
- Exports, saves, signing and FTP uploads keep rotations, GPS, captions and face blurs that live only in the XMP sidecar; FTP uploads use temporary names so hot folders never ingest partial files.
- RAW+JPEG pairs keep their own Develop settings, share one name through rename and moves, and write metadata like Photo Mechanic (JPEG embedded, RAW sidecar).
- Import shows time remaining, offers Eject for memory cards, never skips a different photo that shares a filename, and defaults to your Pictures folder on new installs.
- Develop: type exact slider values, faster navigation between pre-loaded photos, and templates or pastes never weaken face-blur masks.
- Faster folder opening, navigation and multi-photo selection, especially on SD cards and network volumes.
- Upgrading from 2.x shows a one-time What's New sheet and keeps every metadata field the panel showed before; 3.0 sidecars and templates stay readable by 2.x.
- Clearer, plainer error messages and labels throughout, and VoiceOver support for sidebar folders, filmstrip, face bar and about 80 icon-only buttons.
- Settings search, keyboard shortcut recording, Instagram and X web import, text watermarks and the dedicated FFmpeg 9.0.2 build.
- Reliability fixes for quitting with unsaved edits, long batch saves, settings synced from another Mac, Caption, Image Analysis and transcription.

### Changes since 3.0.0-beta.3

- Anonymizer: the single strength slider is replaced by the controls of the Redact Anonymizer plugin (formerly Multi-Layer Anonymizer): **Distortion**, **Blur** and **Mosaic** layer switches; Distortion amount and scale, Blur radius and Mosaic size (with Redact's minimums, so a slider can't quietly weaken a layer); Square, Triangle or Hexagon cells; Cell noise and Colour noise; Desaturate; Blur after mosaic; Frosted glass with amount and colour; and a seed with **Randomize**. The layers now render as separate passes like the plugin (a real Gaussian blur instead of a preview approximation), anchored to the photo so a cropped export matches the preview. Photos anonymized with an earlier 3.0 beta keep redacting and get at least Redact's minimum strength, so weak redactions become stronger; the old strength value is still written, so 2.x keeps redacting them. Pasting and templates still never weaken a redaction.
- Failed saves are no longer silent: Reset All Edits that can't be written (for example on a read-only share) gives the photos their edits back and says which ones; a metadata save into the file that couldn't update the photo's existing XMP file says so and stays unsaved, instead of the old XMP values winning on the next load; Teams, a folder's match setup (teams, startlist, kit colours) and watermark names and default placement report a failed save instead of losing it on relaunch; Remove IPTC says when an unsaved edit couldn't be discarded; a RAW archive whose orientation can't be written fails instead of coming out unrotated. Signing with Content Credentials can no longer delete the original if the signed file can't be put in place and the original can't be moved back: it is kept as a hidden backup and the error says where.
- Templates and Develop: appending a template to a multi-photo selection that still has an unsaved Fill Empty Fields for the same field now asks you to save first instead of silently dropping the fill; Fill Empty Fields says which fields it can't fill on a mixed selection (Date Created, Urgency, Digital Source Type, Image Supplier) instead of doing nothing; resetting only Temperature or only Tint on a RAW that had a preset white balance (such as Daylight) switches it to Custom, so Camera Raw shows the same result; Settings ▸ Metadata Fields picks up validation levels synced from another Mac instead of saving its older copy over them.
- People upgrading from 2.x see a one-time What's New sheet with the main new workspaces, what changed from 2.x, and links to the feature guide and known limitations. New installs don't see it. The Help menu opens the feature guide, known limitations and What's New at any time.
- Import: the sidebar shows roughly how long the copy has left ("About 4 min left") once a few files are done.
- Import: when an import from a memory card or removable disk finishes, the sidebar import banner (and Import Complete) offers **Eject** for it, and explains what to close if macOS can't eject it yet.
- Develop: click a slider's value to type an exact number (units such as K, % or px are optional, and a comma works as the decimal mark); Return or a click elsewhere applies it as one Undo step, Escape cancels.
- Plainer names and messages: Develop and Compare call the edit stored in the photo's XMP the **Main Edit** ("Make Main Edit…" replaces "Promote to Primary…"); voice memo messages talk about the memo's link to its photo instead of relationships and byte checks; Write All and Variable alerts name each photo instead of its full path; model download, Whisper file, analysis archive and Known People iCloud texts say what happened and what to do. The remaining icon-only buttons and the Teams known-person menu now announce themselves to VoiceOver.
- Import defaults to your Pictures folder on new installs (an existing ~/Photos folder from earlier versions keeps being used), and Web Import starts with the folder open in the Browser until you choose another.
- Batch Rename, Develop save and transcription errors in plain language: rename problems list one line per file ("IMG_1.JPG → Match_01.JPG: a file with that name already exists") with technical details tucked under Details; Develop save failures name the photo and say your edits are kept; Whisper failures say what to try next instead of mentioning patched filters or custom builds.
- Clearer error messages for photographers: metadata, rating and caption saves name the photo and give the real cause (disk full, read-only folder, file gone) instead of "sidecar" internals; FTP failures show the plain reason instead of curl output; export, AVIF/JPEG XL, import verification, busy-folder, face-scan folder (including photos still in iCloud), pending-rotation and certificate-import messages say what happened and what to do; a wrong certificate password now says so.
- Description Assistant starts in your Mac's language (Bokmål, Nynorsk or English, otherwise English) instead of always Bokmål; a language you already picked is kept.
- VoiceOver: sidebar folders, the Develop filmstrip, face bar people, Known People rows, quick-list entries and Full Screen face boxes can be opened or selected with VoiceOver (they only responded to mouse clicks). About 80 icon-only buttons (close, clear search, remove keyword, expand/collapse folder, section show/hide and reset, face suggestions and more) now announce what they do instead of a symbol name; disclosure buttons report Expanded or Collapsed.
- First-run dead ends: batch transcription offers Download Language when the Apple Speech language is missing and a Transcription Settings button when the provider isn't set up; the batch Description Assistant links to Description Models; adding a watermark with an empty library opens Watermark settings (and mentions text watermarks); Upload Selected/All explain why nothing happened when there is nothing to upload.
- Upgrading from 2.x: the metadata panel keeps showing every field it showed before, instead of only the seven fields a new installation starts with.
- Metadata sidecars and template bundles written by 3.0 stay readable by 2.x (a Mac still on 2.x sharing a folder no longer sets 3.0's sidecars aside as corrupt).
- Develop: the add-watermark button is disabled once a photo has four enabled watermark layers (the most that render), with a tooltip explaining the limit, instead of adding a layer that silently doesn't appear.
- Transcription: a batch whose final status can't be read back (for example a damaged operations file) no longer stays "running" forever and blocks every later transcription; after about 25 seconds of retries it stops, keeps the drafts it saved and says the status couldn't be confirmed.

- Reliability: moving or duplicating photos while a folder's metadata is still loading no longer sends ratings or captions to the wrong photo; Save As and Archive RAW keep writing to the folder they started in when you switch panes; a long batch metadata save can no longer be cut short by editing another photo, and a photo opened while that batch is writing waits for it so its edit can't undo the batch; RAW sidecars keep ratings, labels and face names written after a batch was loaded, and descriptive batch edits leave Camera Raw settings untouched; Quit, rename and Copy/Paste IPTC wait for saves in progress; Develop pastes and templates made right after moving to a photo are applied once it loads; Full Screen rotate and delete act on the shown photo; new files appear even when the selected photo has a pending draft.

- Performance: opening a folder of JPEG/HEIC photos no longer reads every file in full to check for HDR gain maps (a large saving on SD cards and network volumes); orientation and sidecar checks run off the main thread and skip files the folder scan already knows have no sidecar; metadata loads visible photos first; saving metadata refreshes only the edited photos' pending status instead of re-reading the whole folder; selecting many photos reads at most 8 files at a time and stops when you pick something else; collapsed scopes no longer decode a second preview for every selection; the Metadata panel no longer redraws when unrelated photos change.
- Caption and Image Analysis: Caption no longer shows "wait for the photo to load" when you move on without having typed anything, Write and Copy Previous wait for the current photo instead of acting on the previous one, face boxes follow the photo's crop, and Save & Next on the last photo saves and says so. Image Analysis saves in order and finishes them before switching photos, asks before quitting or switching workspace with an unsaved failed save, includes your drawn map annotations in map and PDF exports, and keeps place searches and Undo with the photo and text field they started in.
- Export and saving: photos rotated in the app now export, save, sign and upload rotated (rotations kept only in the XMP sidecar were dropped), and exported files no longer carry an XMP orientation that makes some viewers rotate them again; GPS added only in the sidecar reaches exports; captions and credits from IPTC-only files survive export to HEIC, PNG, AVIF and JPEG XL; a failed or cancelled export no longer leaves a partial file under the final name, and Sign never leaves an unsigned file in the Signed folder; unedited SDR exports of iPhone-style HDR photos keep their highlights; exports with a size limit decode RAW and large JPEGs at reduced size when no pixel-scale effect depends on full resolution; FTP "as-is" uploads render photos rotated in the sidecar and carry sidecar caption edits on a copy (never on content-credentialed files); watermarks in Full Screen, previews and the browse scopes follow sidecar rotations.
- RAW+JPEG pairs: editing the JPEG in Develop no longer overwrites the RAW's develop settings in their shared XMP sidecar. The JPEG keeps its own develop settings embedded in its file (Camera Raw fields the app doesn't edit are preserved), its named versions keep working, and a JPEG with content credentials is refused rather than altered. A metadata save that would make the file lose its XMP or IPTC block is now refused with an explanation instead of silently dropping the block; a batch carries on past such files and keeps their changes as pending drafts.
- Develop performance: moving to a pre-loaded photo no longer decodes it again or greys out the sliders; slider releases no longer run a hidden full-size render; JPEGs edit from a screen-size texture with full resolution loaded on zoom, and Zoom to 100% uses the real pixel size; anonymizer and film effects reuse their scratch textures; AI masks aren't re-decoded on every brush stroke.
- Import safety: Skip Existing no longer skips a different photo that happens to share a filename (it is copied under a new name with a warning), and a damaged copy already at the destination is never taken as "already imported"; RAW+JPEG exposures keep one name together with their XMP when the destination already has files of that name; "Import new only" recognises earlier imports through a ledger in the library (also after captions were embedded, the copy was renamed, or on another day) and never trusts a path that now holds a different photo; cancelling still finishes sidecars and templates for photos already copied; templates are applied to each photo right after it is verified, without holding up copying, and no longer overwrite captions typed during the import; {seq} numbers exposures, not files; backups are copied from the verified primary; the browser no longer rescans the import folder for every arriving file; the shoot splitter keeps RAW+JPEG pairs together.
- Metadata panel: switching folders, workspaces or panes saves pending edits with the photo's own write mode and folder (a content-credentialed JPEG was embedded into, and a RAW's edits lost); if an edit can't be saved anywhere you can discard it or stay instead of being stuck; a failed save after moving on keeps the edit as a pending draft and says so; Tab moves between fields in Description; a keyword or name typed without Return is kept (Escape discards it); "Use This" on a caption conflict saves; clearing a common Urgency, Digital Source Type, GPS or Date Created across a batch works; Write is no longer stuck enabled after saving to a sidecar; Return and Escape respect Japanese/Chinese input composition.
- Culling: rating or labelling a photo out of the active filter moves to the next photo instead of clearing the selection (in Compare too); in split view, right-click and keyboard actions act on the pane you're using; Full Screen steps through a multi-selection and keeps it, and its commands act on the photo you see; the grid keeps the selected photo in view after you re-sort, filter, rate or resize; the import folder updates while the copy runs; an ejected card or removed folder shows "Folder Unavailable" instead of stale thumbnails; dragging RAW files out of the app takes their XMP sidecar along; Return/Escape in the search field return to the grid.
- Develop: templates and pasted settings never remove or weaken a photo's face-blur (anonymizer) masks; pasting with masks replaces the photo's other masks like Lightroom, templates add theirs and set the rest of the look; muted masks are saved; re-entering Crop keeps the crop's aspect ratio; straightening is one undo step and Undo history survives reloads but not Reset All Edits; Edit ▸ Undo/Redo control Develop and name the step; pasting to several photos reports each failure and keeps the others' settings correct; a RAW macOS can't decode says so; sliders work with VoiceOver and the Up/Down keys.
- Templates and keywords: appending a template to several photos adds its text to each photo's own caption instead of replacing every caption with it, and an empty template field clears the field across the selection; keyword suggestions prefer your own keyword hierarchy over IPTC Media Topics and show the parent path when a name exists in several places; code-replacement lists tolerate Excel's trailing tabs, blank lines and Windows/UTF-16 encodings and pick up edits to the file; variables in every field are processed, and unknown {variables} are flagged in the template editor; plain-text Image Supplier values in templates work; templates and keyword lists refuse to save while iCloud Drive is unavailable instead of saving somewhere they'd be lost; turning on settings sync on a second Mac adopts the first Mac's settings.
- Caption and Analysis performance: Analysis no longer re-reads every case in the folder on each photo change or creates a case for photos you only look at, shows the preview while it loads, and only decodes full resolution for the loupe or zoom; Caption caches and prefetches its preview, badges voice memos without reading whole files, and stops re-reading the folder's face data; Whisper verifies its model once per session instead of three times per memo.
- Faces and Metadata Review: correcting a face group's name, moving a face to another person or deleting a false match now offers to update Person Shown on the photos (only names the app wrote are changed); embedded metadata writes no longer make the next face rescan discard named faces; a copied or moved folder keeps its face names and writes to the photos you have open; face edits are blocked while a scan runs instead of being lost; Known People renames, merges and deletions reach the open folder's groups, and merging lets you choose who to keep; Metadata Review separates people with ";" so "Støre, Jonas Gahr" stays one name, and shows current metadata after you return from another workspace.
- Quitting and long sessions: quitting saves each workspace's edits in turn and choosing "Quit Without Saving" for one no longer discards the others; if saving takes more than a few seconds a "Saving Changes…" prompt shows what is still writing, with Keep Waiting, Quit Without Saving or Cancel Quit; quitting waits for metadata batches and Person Shown writes and warns about running transcriptions and face scans; failures are reported under the workspace they came from. The browser grid no longer leaks a copy of itself on every folder load or workspace switch (memory grew and sorting slowed over a long session); exports release their mask textures, caches scale with the Mac's memory and respond to memory pressure, the face model unloads when idle, and Clean Feed, editor detection, Known People and the IPTC Media Topics vocabulary no longer slow down launch.
- Face blurs (Anonymizer) are kept in every published version of a photo: a JPEG's own masks and blurs survive reloads and reach thumbnails, previews, Clean Feed, exports and FTP; FTP always renders blurred photos (even with "skip rendering edited files") and refuses one whose blur can't be confirmed; an export is refused rather than written without the blur if the GPU render fails; Render & Sign of a camera-signed photo with blurs no longer embeds the original's credential; exports no longer carry the source's camera C2PA data, Photoshop data or embedded previews; dragging a blurred photo out of the app, opening it in an external editor or exporting it from Image Analysis asks first or is refused; Clean Feed never shows the unblurred original (Before, mute, Compare's Original); the names of blurred people are left out of Description Assistant captions; splitting a RAW+JPEG pair no longer gives the JPEG the RAW's develop settings; deleting a blur in Develop sticks even when an older copy is embedded in the file. Also: faces are named left to right on photos rotated in the app, quitting waits for rating/label writes, and an unanswered "Update Person Shown?" comes back after relaunch.
- Watermarks, stills and web import: a watermark whose image is missing is flagged on its layer and reported on export instead of silently disappearing; switching a watermark's size or margin unit converts the value; renames commit when you finish typing; Clean Feed follows the active split pane; video still extraction can be cancelled and stills carry the clip's capture time, location and descriptive metadata; web import follows the metadata write preset, remembers its destination and names batch folders by date and account.
- FTP delivery reliability: files are uploaded under a hidden temporary name (".name….part", fresh for every attempt) and renamed only when complete, so a newsroom hot folder never ingests a truncated photo after a dropped connection, retry or Cancel; servers that refuse such names (dot-file or .jpg-only filters) or refuse renames (write-only drop boxes) get the file directly under its final name instead, and this is remembered per server (Reset Server Compatibility in the server editor); names with letters like "å" are renamed byte-for-byte as stored; a Cancel that arrives while the file is being renamed into place lets the rename finish. Re-sending a photo replaces it on the server instead of adding a numbered copy (renders keep the source name), each failed file shows why it failed in the progress list and Activity, and "Retry Failed" re-sends only the files that didn't arrive. Wrong passwords are tried once (no more retry storms that could lock an account); a server without FTPS, an untrusted certificate and a refused login now say exactly that. The next photo renders and signs while the previous one uploads. Cancel stops the file in transit immediately and removes its partial upload. Deadline delivery continues past a file the server rejects and lists which files failed and why, stops only for server-wide problems, and Resume re-sends just those files; files that a drop box or hot folder hides right after upload count as sent. A host typed as "ftp://host:2121/folder" is split into host, port and folder (existing servers are fixed on launch).
- Keyword lists: importing a file into a Quick List adds to it instead of replacing it; a list you empty on purpose no longer triggers the recovery prompt; deleting or clearing lists asks first; the structured keyword editor asks before discarding changes; Add to Quick List creates the list directly and reports failures; export is disabled when a list failed to load.

- Settings: preferences synced from another Mac now appear without a relaunch and are no longer pushed back over the other Mac's change; the Known People pane opens without freezing; Templates storage shows when iCloud is in charge; Import sees new templates; removing a signing key or a downloaded Whisper/description model asks first; Settings search finds formats such as HEIC and AVIF and no longer lists controls that don't exist; "Always show original thumbnails" and the Show setting apply to both split panes; keyword-list import and export messages are readable; changing the RAW decode profile or decoder version refreshes cached full-screen images, edited thumbnails and Develop's pre-loaded neighbours.

- Faces and keywords: keyword and person picks made while a photo is still loading are applied once it has loaded instead of being lost; face names such as "Støre, Jonas Gahr" stay one person; confirmed jersey players and names after an interrupted scan can be applied; the panel shows face-written names on photos with pending drafts; write failures are no longer hidden when you keep naming; rescans are disabled while another folder is scanning; the face bar clears when the active pane has no folder; the people list no longer loads the whole Known People database on the main thread.
- Rename and moves: RAW+JPEG pairs keep one name and their shared XMP through Batch Rename, moves and Move Rejected (a partner left behind keeps its own copy); dragging several folders moves all of them; sidebar folder actions work in the second split pane; renaming or trashing a parent of the open folder follows it; the rename sheet stays open when references need review; Move Rejected confirms what it did; Open in Editor explains when no editor is set.

- Develop tools: Escape closes the template palette instead of leaving Develop (and keys no longer act on the photo behind it); Escape cancels the eyedropper, brush painting and the crop tool, restoring the crop it started with like Camera Raw; more than eight local adjustment layers is now prevented with an explanation (only eight render) and files that already exceed it show a warning; the white-balance eyedropper, ellipse outlines and AI-mask clicks line up on straightened crops; Load Embedded Crop can be undone; oversized LUTs get a clear error and LUTs are parsed off the main thread; the tone curve's point selection no longer carries over to another photo, and Delete removes the selected point.
- Caption: Full Screen no longer snaps back to the Caption photo after rating or filtering, and never leaves the editor on a video; a transcription that continues after you move on shows its progress and Cancel, reports failures, and its transcript appears when you return to the photo; Fix Next and footer hints name the Deadline profile when one supplies the fields; "nothing to copy" is a brief notice instead of an alert.
- Image Analysis: unsaved case edits after a failed save are no longer discarded when you switch photos or close — choose Retry Save, Discard or Cancel; project export saves first; Escape closes the workspace when there is nothing left to cancel; PDF and image exports confirm with Show in Finder; Import Project works without an open case.

- Import: the chosen destination is kept between imports instead of resetting to ~/Photos; failures after copying (metadata, voice-memo links, backup copies) are recorded per file and shown in the sidebar and Activity, and a dead backup drive no longer reports a clean verified import; skipped duplicates are no longer counted as failures; two same-named files in one import get unique names instead of being overwritten or skipped; template metadata follows the write preset (C2PA JPEGs keep their credential under Professional) and now includes Extended Description and Job ID; progress counts skipped files, shows the metadata step and can be cancelled from the sidebar; a photo's existing XMP sidecar (captions, ratings, Camera Raw edits) is copied with it under its final name; the source list says which other files won't be imported; verification reads back from the disk rather than memory.
- Output Resolution settings now say which exports the limit applies to.

- Performance: navigating and rating no longer re-read whole RAW files to fingerprint them when nothing changed (large win on network volumes); voice-memo badges and folder scans stop issuing per-file lookups; batch rating and label changes update the grid in place instead of rebuilding it for every photo; idle local folders are no longer rescanned every 30 seconds.
- Metadata: a RAW+JPEG selection embeds the JPEGs and writes the RAWs' XMP sidecars, like Photo Mechanic, instead of giving every photo a sidecar; batch sidecar and history saves wait for an earlier write instead of cancelling it partway through.

- Browse: dragging photos out of the grid no longer switches the sort to Manual; Shift+Arrow can shrink a selection again; rating, label and date sorts break ties by filename; closing a folder while it loads no longer leaves "Loading images…" on screen; new files appear while a search is active; file operations queue instead of cancelling each other; pending metadata has its own badge, separate from Edited; filter bars work with VoiceOver and the None label chip is visible in light mode.
- Metadata: keywords and people containing commas stay intact on every save; typed text is kept on Next/Previous, Copy/Paste IPTC, exports and Quit; batch edits can clear a shared field and undo a just-added keyword; batch writes and Paste IPTC update pending drafts too; RAW photos in a batch write get their XMP sidecar instead of failing the batch; pending drafts can be written or discarded from the panel; unresolved template variables are kept as a pending draft instead of being written literally; Copy IPTC copies the full record except per-photo identifiers.
- Develop: edits and pastes made while a photo is still loading are no longer lost (editing waits for the photo's settings); the HDR toggle is saved and undoable; single and multi-photo paste give the same result; Reset (keep crop) clears everything except the crop and hides when there is nothing to reset; Undo/Redo and curve resets save immediately; the filmstrip shows edited thumbnails; navigation requested during a save is applied afterwards; very large panoramas no longer leave the sliders disabled; a slider double-click reset is one undo step.
- Saving: cancelling an export during its metadata step no longer blocks later exports; Develop Save follows the Export Location setting, never overwrites, and confirms with Show in Finder; export results list why each file failed and offer Show in Finder; Save As folders are named after the chosen format; Duplicate keeps the XMP sidecar; Move to Trash takes the photo's own sidecars with it; Back Up Edited Files includes Develop saves, custom export folders, FTP renders and XMP sidecars; FTP uploads that stop early say so; failed signing no longer leaves unsigned files in Signed folders.
- Caption: Full Screen keeps typed captions and returns to the photo you navigated to; the preview uses the right photo's Develop settings and shows a message when it can't be decoded; Fix Next skips hidden fields; Write works on the last photo; Escape leaves the field before closing the workspace; the filmstrip follows the current photo; a running transcription finishes and saves when you move on; the Description Assistant remembers its language and keeps a suggestion under review open.
- Image Analysis: Escape cancels the current drawing or tool instead of closing the workspace; exports continue when you pick another photo; project export/import show progress and can be cancelled; the pixel readout uses full-resolution source pixels (or says when it shows preview pixels); evidence JPEG/PDF rendering no longer blocks the window; a failed case save shows Retry Save instead of closing the case.

- Paste IPTC, import templates and multi-photo Develop paste now reach RAW files through their XMP sidecar instead of silently skipping them. Photos set to Save History Only are reported, not changed.
- Develop paste updates an existing XMP sidecar on JPEG/HEIC too, so the pasted settings are not replaced by older sidecar settings on reload; target masks and crop are kept when the copied settings have none.
- FTP Upload is blocked with a message when Develop settings can't be read, instead of sending edited photos unedited.
- FTP delivery: new servers default to FTPS (SFTP never worked — macOS's built-in curl has no SFTP; existing SFTP servers are flagged with a one-click switch to FTPS); an upload that can't start (e.g. missing password) keeps the Upload sheet open with the reason, and reopening the sheet no longer turns a failed run's banner into "Upload complete"; Develop edits are applied even when a photo's metadata can't be read; uploads give up on a dead or stalled server after about a minute instead of hanging; cancelled uploads appear in Activity; wrong credentials stop the batch after the first file; passwords with spaces or '#' work; Save requires a user name and password; Test Connection passes when only the upload folder is missing (uploads create it); deleting a server asks first; Settings and the Upload sheet always use the latest saved servers.
- Activity: Clear History (with confirmation); large imports keep every failure but store at most 200 successful file rows per entry; the Deadline delivery sections only appear when there is something in them.
- Batch metadata saves report completion only after the file and XMP writes finish.
- Description Assistant defaults to a local model when Apple Foundation Models is unavailable on the Mac.
- Fix current-location lookup in signed builds (location entitlement under the hardened runtime).
- Voice memos: finding the matching WAV no longer reads every photo in the folder, transcription no longer rewrites the whole Whisper model to disk for each memo, and batch transcription can't be blocked by accumulated history.
- Warn in Settings that Norwegian (NbAiLab) Whisper models translate speech in other languages into Norwegian.

- Keep export-side JSON/XMP inspection and stale-sidecar checks off the UI thread. Serialize the source snapshot with metadata writes and avoid redundant embedded reads for rating/label-only sidecars.

- Preserve comma-containing IPTC keywords, people and organisation values during edited export and sidecar sync. Include pending JSON/XMP metadata when saving from Develop.

- Add a keyboard preview and key recording in Settings for file, browsing, metadata, export, scopes, upload, rating and label shortcuts. Show free keys across modifier layers, confirm occupied-key reassignment, retain culling aliases and keep native menus in sync. Preserve existing custom culling bindings when upgrading profiles.
- Keep Develop keyboard handling within its own window; honor reassigned or removed keys in Browser, Comparison and Caption. Normalize shifted keys and distinguish backward/forward Delete while recording.
- Export the newest pending metadata draft when an older XMP sidecar exists, including explicitly cleared editorial fields.

- Refresh browser metadata in place when order and filter membership are unchanged, reducing repeated sorting and preview warming during folder reads.
- Preserve newly selected ratings and color labels when older background metadata reads finish during or after their writes.
- Keep the right-hand metadata panel responsive across single/batch selection changes and stop cancelled selections before they enqueue another metadata read.

- Keep Caption responsive while durable actions save queued drafts, freezing editing until the save finishes. Move web import file preparation, verification and provenance writes to a background worker while retaining partial downloads for recovery.

- Improve image and folder navigation responsiveness with bounded prefetch preparation, background sidecar reads and deduplicated sidebar scans. Reuse structured tagging indexes and avoid whole-folder sorting after unchanged rating and label write completions.

- Search Settings by category, control label, or related term, with matching-control hints, Command+F focus, and clear and Escape actions.

- Import selected images and videos from Instagram and X post URLs, preserving originals alongside attributed working copies and provenance records. Update gallery-dl and yt-dlp separately from the app in Web Downloads settings.

- Update bundled FFmpeg to the dedicated Photo Agent 9.0.2 build, preserving canonical Whisper output, bounded timestamps and failure reporting.

- Create reusable text watermarks beside the overlay settings, with multiline text, font styles, color, transparency and a live preview.

- Add read-only Develop batch recovery inspection in Automation Settings, including interrupted writes and unreadable checkpoint evidence.
- Recheck retained Develop authority and source bytes after embedded metadata serialization, preserving physical write evidence when completion is refused.
- Connect retained face-scan intents to scanner authority checks and preserve committed thumbnail, document and reset evidence after refusal.

## 3.0.0-beta.3 — 2026-10-11

This third public beta continues 3.0 testing. See [known limitations](docs/limitations-3.0.md). Back up application data and test with copies of photos: this beta replaces the stable app and shares its data locations, and older versions may not understand data written by 3.0.

### Highlights

- Add image-based description drafts, microphone dictation, description styles and saved custom presets, with individual and batch review.
- Add Apple Foundation Models as an on-device Description Assistant provider on macOS 27; preserve explicit provider choices.
- Expand local description models with download sizes, RAM guidance, shared model discovery and embedded GGUF chat templates; separate model downloads from assistant settings.
- Add video still extraction with timecode markers and 16-bit JPEG XL output.
- Expand Pixel Analysis rendering, channels, loupe, comparison and verification tools, and improve C2PA badges.
- Support multiple structured keyword lists and live multilingual IPTC Media Topics updates.
- Add a collapsible face bar; remove stale faces, groups and jersey numbers after removal-only incremental scans.
- Improve import voice-memo badges, transcript retries, Activity progress and batch description retry behavior.
- Improve Whisper setup, cancellation, signed model recovery and cache cleanup; request GPU acceleration by default while preserving explicit CPU choices.
- Add retained-operation discovery and revision-bound Develop-template inspection and previews to local MCP automation, sharing production write capture and decoder state.
- Improve archival descriptions and metadata field editing. Deadline Workspace UI is deferred to 3.1.

### Development

- Keep PR CI focused on repository validation; retain clean builds and the full test suite for main and manual runs, with local testing before pushing PRs.

## 3.0.0-beta.2 — 2026-10-04

This second public beta continues 3.0 testing. See [known limitations](docs/limitations-3.0.md).

### Highlights

- Added the local Description Assistant with reviewed grammar and wording proposals,
  Bokmål/Nynorsk/English support, and explicit Borealis/Gemma 3 Q4 model downloads.
- Added batch transcription language selection without changing the Settings default.
- Added multilingual Whisper Turbo and Large v3 model downloads, plus Norwegian NbAiLab models.
- Simplified batch transcription: pressing **Transcribe N Photos** authorizes and starts the batch.
- Moved transcription cancellation beside the active process as a red circled X, and gave
  Activity History a separate heading above its filters.
- Fixed nested sidebar folders missing disclosure chevrons until they were opened.
- Added voice-memo play/pause support for the media key and widened the Caption language picker.
- Restored required bundled AuraFace model validation and hardened operation recovery,
  model admission, and signed description-runtime packaging.
- Separated normal face scans from explicitly confirmed **Faces + Jerseys** scans.

## 3.0.0-beta.1 — 2026-10-03


This is the first public beta of 3.0, intended for testing. See
[known limitations](docs/limitations-3.0.md) and the
[release qualification handoff](docs/release/release-completion-handoff-2026-10-02.md).
Use copies of photos and back up application data before testing. This beta uses the
same application identity and data locations as the stable app; installing it replaces
that app. Older versions may not understand data written by 3.0.


- Added Counter photo markup with independent color sequences, automatic renumbering after deletion,
  and count evidence in Analysis and PDF reports. Photo layers can be filtered by type and color,
  with grouped show/hide controls in Pixel Analysis and OSINT.

### Highlights

- Added **Find matching voice memo…** in Caption for existing Sony photo/WAV folders opened
  directly. Camera evidence and the full adjacent inventory are checked before explicit link
  confirmation; saved links never overwrite existing relationships or modify the photo/audio.

- Added `start_voice_transcription` through the matching signed helper and running app. Native exact
  provider review, checked consent and **Allow Helper to Start Once** grant one start for 60 seconds.
  Provider changes, consent withdrawal, repeated review and dismissal revoke the session grant.
  Scheduling acknowledgments do not claim admission or completion; linked retries never replay.
- Fixed persistent automation clients retaining cached folder/enablement authority. Authorization
  reads now refresh shared preferences, report refresh/persistence failures, and discard a failed
  pending grant before a later read can publish it. Revocation and regrant retain distinct generations.
- Added an authenticated local handoff from the bundled helper to native transcription review.
  `open_voice_transcription_review` opens an exact retained request/epoch in the running app;
  both processes verify the matching signed pair. The UI revalidates and clears prior execution
  consent. The response acknowledges review presentation or an exact linked operation handle,
  never consent, inference or completion. Starting work requires the separate native one-use grant.
- Fixed Apple speech cancellation returning before analyzer teardown completed. Recognition,
  finalization and result collection now share one awaited cleanup task, retaining source access
  until teardown finishes.
- Added a separate transcription intent inbox in Automation Settings. MCP clients can queue
  epoch-bound requests for exact ordered previews, inspect their intent and cancel before admission.
  Native provider review now displays the exact locale or model/runtime and options, with separate
  explicit consent to durably linked execution. Whole-set rooted reservations guard recognition and
  verified create-only draft saves; existing transcripts refuse admission, changed inputs refuse saving,
  and cancellation retains saved drafts. Closing Settings preserves admitted work. Explicit confirmed cleanup now retires
  requests cancelled before admission while preserving awaiting and admitted evidence.
- Added internal exact-operation transcription admission and linkage before recognition. Reserved
  operation identities and one-way retained admission prevent uncertain work from replaying;
  this coordination foundation supplies no provider consent on its own.
- Native batch transcription now refuses raw relationship rewrites and equal-byte carrier
  replacements after confirmation, including a final revision check inside create-only draft saving.

- Added immutable automation previews for ordered voice-transcription batches of up to eight
  photos. Exact photo, relationship, WAV and metadata revisions plus requested provider options
  are retained for five minutes and rechecked on retrieval. Previews grant no execution consent.

- Added read-only automation inspection of saved photo/WAV relationships with rooted file
  admission and exact revision evidence. This inspection does not decode audio or establish
  provider readiness; authenticated transcription start requires a separate native one-use grant.

- Transcribe a captured selection of up to eight voice memos from Caption after explicit
  provider/language consent. Ordered results distinguish saved, unapproved drafts from failed,
  cancelled or uncertain items; cancellation keeps drafts already saved. Changed inputs and
  existing transcripts refuse admission. Authenticated helper start uses separate native one-use consent.

- Restore identified interrupted XMP publications from Automation Settings after a separate confirmation.
  Original metadata is restored or originally absent files are removed; durable restoration receipts
  support resuming recorded progress. Changed or uncertain files remain blocked.
- Expand automation template field references to retained people, creators, organisations and
  scene/subject-code lists, including bounded recursive resolution.
- Restore missing signed Whisper rollback-candidate content without changing the active model,
  consuming rollback or lowering replay protection. Production lifecycle integration remains open.
- Close automation operations conservatively when an executor reports cancellation without a
  cancellation request, preventing stranded running records.

- Retain installed XMP and app-history identities during reviewed publication, including interrupted
  writes, and show retained identity evidence in recovery inspection. Full restoration remains open.
- Resolve bounded acyclic `{field:key}` chains in automation template previews and report every
  source field used. Cycles and template-modified sources are refused.
- Add internal recovery of missing Whisper model content using the existing authenticated ledger,
  preserving rollback and replay protection and refusing existing corrupt or externally created files.

- Added **Inspect Retained Recovery** and **Resolve Unchanged Staging** in Automation Settings.
  Exact unchanged photo and metadata identities are required; partial writes remain blocked and
  recovery bytes are retained. Dismissing Settings cancels pending recovery work.
- Added bounded retained scalar `{field:key}` variables to automation template previews, with
  production interpolation parity and refusal of cycles or same-template source changes.
- Added internal verified duplicate cleanup for legacy Whisper staging files; production signed
  model integration and missing-ledger recovery remain unfinished.

- Fixed intermittent automation plan preparation refusal at fractional-second expiry boundaries.

- Added per-photo `{filename}` resolution to single and batch automation template previews for
  Headline, Description, Extended Description and Instructions, with exact photo authority and
  explicit resolved-value evidence.
- Added native **Publish Approved XMP** with exact-candidate consent, recoverable XMP installation,
  verified app-history reconciliation and durable completion disposition.
- Added verified-byte signed Whisper install/update/rollback transactions; production descriptor
  and Settings integration remain unfinished.

- Added native **Approve XMP Candidate** consent after a verified dry run, with separate C2PA and
  pending-draft acknowledgements, expiry and revocation.
- Expanded literal template previews to Media Topic, Genre and Image Supplier structured values.
- Serialized signed Whisper release-ledger transitions across cooperating processes; installed-model
  lifecycle integration remains unfinished.

- Expanded literal metadata-template previews to creators, organisations, scene/subject codes, date,
  country, source type, urgency, rights URL and digital GUID, matching editor semantics. Added
  `preview_metadata_template_batch` for 1–8 exact-revision photos with all-or-error results.
- Added separate exact-candidate XMP publication-consent and persistent signed Whisper release-state
  foundations. They do not yet enable physical publication or change the production model installer.

- Added `preview_metadata_template` to local automation: exact template/photo revisions, read-only
  Append/Replace previews for literal descriptive fields and Person Shown, and refusal of unsupported
  or stale inputs. Batch application and template variables remain under implementation.
- Added bounded XMP recovery-material storage and signed Whisper descriptor/transition foundations.
  These do not enable physical publication or switch the production model distribution authority.
  Writable operation-storage admission now flushes ancestor directory entries before recording work.

- Added **Verify XMP Dry Run** to native proofreading review. It checks a temporary production-written
  sidecar, verifies editorial and parsed preservation evidence, and refuses stale plans without
  changing live carriers. Publication remains unavailable.
- Managed Whisper lookup and download now bind verification and transfer staging to the admitted
  cache directory, reject writable shared model files, and clean up cancelled or failed partials.

- Added native automation operation history with cancellation requests and confirmed removal of
  completed records. Abandoned managed operations are identified using process locks when history
  opens or refreshes; uncertain effects remain visible and protected from removal.
- Managed Whisper model removal is now bound to the validated cache directory, succeeds when the
  cache is already absent, and respects cancellation before deletion.

- Settings → Automation can now apply an exactly reviewed and approved proofreading plan to a
  pending local metadata draft. Source and XMP bytes remain unchanged; photos open in metadata
  editors and unsupported private extensions are refused. A retained operation reports verification,
  cancellation or recovery separately from physical publication, which remains unavailable to MCP.
- Added repeatable bundled Whisper process checks for model refusal, CPU inference, canonical
  transcript output, timestamp bounds and destination failures; model-free checks run in repository CI.

- Bundled Whisper model setup now recovers cleanly from cancelled downloads and failed removal.
  Installation rejects changed storage and unsafe files, and failed transfers preserve existing models.
- MCP proofreading previews now record expected values for every production metadata verification
  field, including unedited localized Titles. Older previews require preparation again; metadata
  commits remain unavailable until physical preservation and recovery are implemented.

- Moved Whisper provider, files, language, translation, GPU and consent setup into Settings →
  Transcription. Caption retains a compact Transcribe action, a Settings shortcut and collapsible
  transcription details. Setup remains available for the app session; quitting resets consent.

- Custom Whisper now saves language, English translation and GPU request settings, and retains
  the exact request in transcript evidence. Translated drafts use a new provenance schema.
- MCP exposes durable operation status and cooperative cancellation requests. Production workflow
  executors beyond native pending drafts remain unconnected; cancellation is not reported as completion.
- Proofreading consent now handles expiry and delayed approval completion safely after clearing,
  changing plans or leaving the review.

- Settings → Automation now displays exact proofreading plans with before/proposed values,
  validation warnings and expiry. Inspection rechecks current authority and carrier revisions;
  exact-plan local approval and revocation are available; metadata commits remain unavailable.

- Custom Whisper selections now survive Caption closure and app relaunch through security-scoped
  bookmarks. Every session still requires execution consent and fresh file identity checks;
  Clear Custom Files forgets the retained selections.
- Local MCP now discovers transcription provider IDs and setup guidance, with explicit unknown
  app-session readiness and no helper transcription execution.

- Caption now offers explicit Custom FFmpeg Whisper setup, execution consent and transcription into
  the existing editable review flow. Provider choice and custom file bookmarks persist; consent is session-only.
  Apple Speech remains available, with no automatic provider fallback or model download.
- IPTC previews now bind exact carrier hashes, production preservation baselines and RAW-safe write-policy
  alternatives. They remain read-only; approval, physical write verification and commit recovery are pending.

- Read-only IPTC proofreading plans now survive helper restart in a private, bounded local archive.
  Retrieval still rejects expiry, changed authorization, altered photos and corrupt stored plans.
- Added internal custom Whisper artifact identity admission with explicit unverified provenance,
  bounded revocable receipts and authorization checks before and after inference. Provider selection
  and trusted model delivery remain in development.
- Corrected the candidate FFmpeg Whisper emitter to bound timestamps to supplied audio and retain
  exact sample-based chunk origins. The bundled production binary is unchanged.

- Fixed persistent MCP clients timing out during initialization: the helper now responds to
  available input without waiting for the client to close STDIN.
- IPTC proofreading previews now share production field normalization and validation, retain exact
  requested values, and require explicit clear operations for empty values. Writes remain unavailable.
- Added an internal FFmpeg Whisper transcription adapter with source revalidation and durable
  model/build/language/segment evidence. It returns unapproved drafts; provider UI and trusted
  binary/model installation remain pending.

- Added read-only `get_iptc_patch_plan` retrieval with immutable previews, expiry and fresh
  authorization/source checks. Revoking and re-enabling identical folder access invalidates old plans.
- Added the internal FFmpeg Whisper process runner with exact input snapshots, bounded output,
  deadlines and cancellation. Marker-only silence yields no speech; the rebuilt binary, model
  lifecycle and user-facing provider integration remain pending.

- Added read-only MCP `prepare_iptc_patch` previews for supported descriptive text, Keywords and
  Person Shown fields. Exact source/sidecar revisions reject stale proposals; before/proposed
  values and legacy IPTC byte-limit warnings are returned without changing files. Commit remains
  unavailable.

- FFmpeg AVIF export now retains the selected color primaries and transfer when encoding
  ICC-tagged rendered TIFFs, preventing unspecified color signaling in exported files.

- Local MCP now distinguishes invalid JSON from invalid requests, rejects malformed lifecycle
  messages, and keeps oversized or unencodable responses within the protocol output bound.

- Template import confirmation now binds the exact previewed folder and JSON inventory,
  refusing stale bytes, newly occupied targets and ambiguous IDs before overwriting.
- Added read-only MCP `list_templates` discovery by stable UUID for explicitly authorized
  default local or custom metadata/Develop template folders. It returns names and revision hashes without
  exposing field values or granting template-application authority.
- Image conversion now restricts FFmpeg input and output protocols to local files and
  refuses nonlocal paths, preparing for the separate Whisper-capable artifact integration.

- Template saves and deletion now check the exact loaded file bytes and storage-folder
  identity. Reloading a list cannot authorize an older open draft, and ambiguous filenames,
  duplicate IDs and conflicting shortcut records refuse mutation.
- Template saves preserve supported extension fields. Unsupported nested Develop settings,
  numeric extensions and ambiguous JSON refuse an overwrite while keeping the original file.
- Metadata and Develop template rows expose separate, named Edit and Trash actions.
  Editors focus the name field on opening, support Escape to cancel and Return to save.

- Metadata and Develop template editors retain the storage folder where the template was
  opened. Saving or deleting after the folder changes refuses before touching the new store.
  Stale template deletion also refuses changed, missing, unreadable and duplicate records.
- Develop templates now have a versioned JSON format with legacy migration; newer or
  unreadable stored templates are preserved instead of overwritten.
- Added the read-only MCP `list_metadata_fields` catalog, with stable editorial JSON keys,
  typed scalar/list/structured values and shared read limits. It does not enable mutations.

- Existing metadata and Develop template editors now refuse saves when their original
  template changed, disappeared, became unreadable or has duplicate identities. Refusal
  preserves the draft and shortcut assignments, with guidance to reopen or Save as New.

- Metadata and Develop template transactions now reserve their storage folder across
  Photo Agent processes. Busy saves, deletes, imports and exports refuse before changing
  templates, and can be retried after the competing operation finishes.

- Delete Group & Photos now reserves its folder before Trash, reconciles the confirmed
  face selection against the latest saved data, and preserves newer faces and group edits.
  Busy folders refuse before moving photos; failed face-data saves retain visible results
  and report any photo moves that already completed. Queued stale edits cannot restore
  faces removed by the group transaction.

- Individual face deletion now removes only the selected face IDs from the latest saved
  folder data. Newer faces and group names are preserved, and busy-folder or failed-save
  errors retain visible faces and thumbnails for retry. Queued stale edits cannot restore
  faces deleted by this transaction.

- Photo-based face deletion without a loaded folder now holds one reservation from loading
  through document save and thumbnail cleanup. Failed saves retain visible faces, and a
  document pointing to another folder is refused before writing.

- Photo-based face deletion now reserves fallback folder loading before corrupt-data recovery,
  reports busy failures, and handles equivalent folder URLs with or without trailing slashes.
  Failed automatic expiration cleanup now reports its error while retaining visible results.

- Opening a folder now reserves face-data expiration and corrupt-document recovery against
  competing photo operations. Busy reloads preserve that folder's displayed results; metadata
  and rename document reads preserve corrupt files for later explicit folder recovery.

- Interactive face-data saves and deletion now reserve their folder against overlapping local
  automation and face scans. Busy deletion preserves displayed results and durable data so it
  can be retried after the other operation finishes.

- Face scans now reserve their folder against overlapping MCP reads and retained photo writes through
  final result persistence. A busy folder refuses a full rescan without clearing existing face results.

- Added `get_photo_metadata` to the bundled local MCP helper. It reads one authorized photo and returns
  typed effective editorial metadata, per-field carrier selection, pending/conflict state and captured
  revision tokens. Busy photos, changed authority, malformed carriers and oversized output fail without
  modifying files or returning a partial record.

- Bundled the reviewed AuraFace face model with the app so face recognition works offline immediately, without a separate model download.
- Updated SwiftMediaMetadata to 3.0.1. Sony RTMD track discovery now avoids materializing top-level
  media payloads while retaining file-absolute sample offsets, reducing peak memory use when scanning
  supported Sony video metadata.
- Added the first local automation foundation: a separately signed, hardened-runtime STDIO MCP
  executable bundled with the app. Automation is off by default; Settings manages explicit folder
  grants and a copyable Codex install command. The initial server exposes read-only capability,
  authorized-root and path-admission tools, rejects aliases/links, traversal, special files,
  changed roots and Photo Agent private folders, and never opens a network listener.
  Face, template and physical metadata mutation tools remain under implementation; transcription
  start is connected through exact native consent and the shared operation/recovery boundaries.
- Retained field mutations, variable/template metadata completion, Write All and Primary Develop
  saves now reserve their photo and folder across processes while they prepare, write and verify.
  A competing operation is refused before a metadata write begins; the bundled MCP helper shares
  the reservation code for upcoming tools.
- Automation Settings now supplies copyable setup for Codex CLI, Claude Code, OpenCode 1.x and
  OpenCode v2, using each client's local STDIO MCP configuration format.
- Local automation now reports the same supported photo input extensions used by the Browser,
  distinguishes RAW sidecar formats from format-dependent embedded writes, and rejects malformed
  tool-call arguments and unknown tool names at the proper MCP boundaries.
- Local automation can now inspect one authorized photo's opaque source, adjacent XMP and owned
  app-sidecar revision tokens through the shared photo reservation. The read exposes carrier
  presence without returning private metadata values; typed IPTC inspection remains in progress.
- Move and Reject now preserve proven voice-memo companions with verified staging, rollback and
  shared-memo handling. Destination metadata is protected from orphan-sidecar collisions, and
  toolbar actions have independent accessibility identities.
- RAW archive now preserves a proven voice memo as an independent WAV plus relationship record
  across JPEG XL, TIFF and DNG outputs. Rendering and optional C2PA signing complete in private
  staging before the image, XMP and memo bundle is installed or rolled back together.
- Voice-memo relationships now retain photo and WAV content identity. Caption can recover a missing
  adjacent memo from a user-selected WAV, automatically accepting exact bytes or requiring explicit
  replacement confirmation when bytes changed or a legacy relationship has no historical proof.
- Caption can find a moved voice-memo relationship inside a user-selected folder. Exact photo and
  WAV identities are reassociated into a verified adjacent copy; duplicate, changed and missing
  results remain explicit and selected source files are preserved.
- Caption can explicitly transcribe an associated WAV with Apple on-device speech. Language assets
  are shown and downloaded only on request, work is cancellable, and exhausted speech-language
  reservations can be released explicitly before retrying. Malformed/empty audio, recognition and
  language-install failures remain non-destructive, and the exact WAV is revalidated before an
  editable draft is shown. Reviewed text can now be approved into a versioned, exact-WAV-
  bound app sidecar record; editing revokes approval, serializes the latest complete review, and
  finishes that durability boundary before photo or locale navigation. Replacement transcription is
  unavailable while review persistence is active. Approval now verifies and returns the canonical
  stored timestamp representation instead of falsely reporting corruption when the originating
  clock includes fractional seconds. The carrier-neutral
  `{voiceMemoTranscript}` template variable resolves only that exact approved review and revalidates
  it before metadata writes or retries. Application is limited to Description, Extended Description,
  Headline and Instructions, and an
  affected-image sheet shows exact Append/Replace before-and-after values before confirmation.
  Cancel writes nothing; one invalid transcript authority refuses the complete batch before any
  mutation. The native workflow now verifies keyboard Cancel/Confirm, all four supported metadata
  destinations and ordinary read-back after relaunch. It also verifies two-photo all-or-nothing
  refusal for missing, unapproved and stale authority, plus exact application of two distinct approved
  reviews. The preview now exposes stable summary, photo and field groups to assistive technology,
  moves accessibility focus to its heading and announces preview, refusal, cancellation, success and
  failure without speaking transcript text or filenames. Approval by itself never changes an IPTC field.
- Deadline profiles now explicitly exclude voice-memo WAVs, include proven companions when
  available, or require one for every image. Preflight and confirmation show the disposition;
  included WAVs are identity-bound into the frozen plan, copied and hash-verified in staging,
  uploaded with resumable evidence, and represented in privacy-safe local receipts.
- Added source-revision-bound Image Analysis with Pixel Analysis and OSINT modes, linked true-pixel
  inspection, photo/map annotations, measurement, timeline evidence, map context, offline
  solar-position directions, portable projects, and immutable PDF reports.
- Added synchronized two-image comparison with side-by-side, stacked, and wipe layouts across Browser,
  Develop, full-screen, and Clean Feed, plus app-private named Develop versions with verified promotion
  to Primary XMP.
- Reworked Pixel Analysis around a larger, full-height image surface with Evidence and Scopes in
  a right-side inspector; added Alpha and fixed-parameter Edges views, plus privacy-labeled links
  to Meta's Content Seal checker and Google's SynthID check in Gemini.
- Added Caption Workspace, Batch Rename, Deadline profiles, frozen preflight, and verified staged
  FTP/FTPS/SFTP delivery for deadline-oriented editorial workflows.
- Expanded the descriptive IPTC/XMP model with editorial role, organisation, country-code, rights,
  urgency, Scene/Subject Codes, Media Topics, structured Genre, Digital Image GUID, canonical PLUS
  Image Supplier identifiers/structures, ordered creators, precision-aware Date Created, structured
  creator contact, and created/shown locations, with schema-safe persistence and semantic read-back.
- Separated Headline carrier writes from localized Title: Headline edits no longer create, clear,
  or replace `dc:title` or IPTC-IIM Object Name metadata.
- Added local delivery receipts and resumable workflow evidence in Activity, with explicit cleanup and
  privacy-limited summaries.

The 3.0 core does not include an AI-origin model, automatic AI-artifact or clone detection, or a
sun/shadow consistency verdict. External authenticity-check commands open provider pages and do not
upload the current image from Photo Agent.

### Delivery boundaries

- Deadline Send supports staged derivatives only: SDR JPEG/TIFF and HDR Adaptive JPEG gain-map/16-bit
  TIFF. Writing or delivering originals and XMP-sidecar-only delivery are rejected.
- Delivery parses exact staged bytes to verify resolved metadata and checks unrelated metadata
  preservation before upload. C2PA remains an **experimental preview**; carriage evidence does not prove
  that a credential remains valid for a new rendition.
- Remote existence and byte size are non-cryptographic acknowledgement evidence, not a remote hash.
  The path-based transport retains a narrow time-of-check/time-of-use interval after its final local
  SHA-256 check. SFTP currently supports password/netrc authentication, not SSH private keys.
- Delivery receipts and retained workflows remain local rather than iCloud-synced. Credentials and
  editorial metadata values are excluded from Activity summaries; workflow/staging cleanup requires
  explicit confirmation.
- Voice-memo delivery defaults to exclusion for migrated profiles. Optional and required inclusion
  accepts only a persisted, exact-revision WAV relationship; matching adjacent filenames alone are
  never delivery authority.

### Reliability and compatibility

- Teams and Watermarks preserve unreadable iCloud conflict versions for recovery and avoid displaying
  conflict merges that could not be saved.
- Known People archive imports refresh cached thumbnails even when a later person-record write fails.

- Command-S export now preserves originals and existing renditions when a derived filename collides,
  appending a number for same-folder exports, RAW/JPEG siblings, and selected files that share a
  basename. Metadata copying also rejects source/destination aliases before touching either file.
- Exported files now remain visible in Finder and iCloud Drive after atomic metadata rewrites;
  image, audio, and video metadata writes explicitly preserve the destination's visibility, and
  the export pipeline clears any hidden staging-file flag before reporting success.
- Import can discover Sony WAV voice memos on the same card as RAW or JPEG images, or use an
  optional second media source. RAW Only, JPEG Only, and Both apply across both sources; matching
  image variants retain verified WAV companions. WAVs may be recorded arbitrarily later but are
  rejected if they predate capture or lack a matching image anchor on their own source.
- Caption Workspace can explicitly play and pause a persisted WAV voice memo, displaying its
  filename, duration and missing/unavailable state. Navigation stops playback; no transcription
  or metadata mutation occurs implicitly. A missing memo can be located from Caption; verified exact
  bytes restore automatically, while changed or legacy candidates require an explicit destructive
  replacement confirmation. A photo without an adjacent record can search a selected folder for an
  exact moved relationship; filename-only, changed, duplicate and missing candidates are never
  adopted. Duplicate preserves a verified image/WAV relationship in independent copies with
  collision protection and rollback on failure. Apple on-device transcription is an explicit,
  cancellable action with a language picker and separate asset download. Its editable result remains
  in memory until explicitly approved; approved generated/reviewed provenance survives ordinary
  metadata saves, cleanup, copy and relocation without being applied to an IPTC field automatically.
- Import now creates the destination reveal folder before handing it to the browser, preventing a
  transient “Couldn’t Open Folder” error at the start of a memory-card import.
- Replaced the thumbnail toolbar's bound sort picker with an explicitly titled sort menu so the
  active mode remains visible and cannot change merely because the app loses focus on newer macOS
  releases.
- Browser search now keeps its active editor while filters temporarily produce no results, so typing
  can restore matches without clicking the toolbar field again.
- Quick List additions and Keyword Lists iCloud route changes now perform coordinated file access
  away from the main thread, reject stale completions, and preserve list contents when local and
  cloud copies are reconciled.

### Documentation

- Added a deterministic metadata-field support table generated from the stable field IDs, writer keys,
  authoritative overwrite registry, and semantic read-back rules. External Adobe Bridge, Photo Mechanic,
  and real-server validation remains explicitly unclaimed where no completed evidence exists.
- Added a 3.0 feature guide, consolidated known-limitations document, and privacy draft covering local
  storage, optional iCloud sync, network features, reports, delivery evidence, retention, and deletion.
- Reconciled the README feature and licensing summaries with the implemented investigation, comparison,
  named-version, metadata, and Deadline scope. External legal/privacy approval and the remaining manual
  release-candidate gates are not claimed.

## 2.2.0 — 2026-07-30

### Highlights

- Added a Film Emulation section with Grain, Halation, Bloom, Vignette, and Edge Blur, rendered on the GPU and carried through scopes, templates, and export.
- Made the Develop inspector configurable: hide individual sliders, reorder whole sections, and manage it all from a dedicated Develop Sliders settings tab.
- Made the metadata editor's IPTC field list configurable and added Sublocation, Province/State, Instructions, and Source.
- Added an Advanced Export workflow with full-resolution encoded previews and independent SDR and HDR format, quality, gamut, TIFF compression, and destination controls.
- Added Adaptive HDR JPEG gain-map export and a dedicated 16-bit Rec. 2020 PQ JPEG XL conversion workflow for RAW files.
- Added global Sharpness, Clarity, and Dehaze controls, with consistent Develop preview, scopes, export, XMP, template, and copy/paste support.
- Reworked Import around a clearer import name, primary destination, and optional additional copy, with advanced settings collapsed into a concise summary.
- Added existing same-date folder suggestions and stronger duplicate detection that checks destination files by name, size, and a quick content checksum.
- Face scans now continue in the background while navigating between folders, with live progress, cancellation, and completed-scan history in Activity.
- Improved cropped-image sharpness, full-screen and RAW loading responsiveness, file-operation safety, deletion feedback, and CIE chromaticity scope accuracy.

### Export and HDR

- Replaced the standalone RAW-to-JPEG-XL command with an “Archive RAW as…” menu for unedited 16-bit JPEG XL or TIFF decodes using either Linear RAW or Camera RAW, plus lossless and lossy DNG conversion when the free Adobe DNG Converter is installed.
- Added clear disabled-state guidance and an official Adobe download link when DNG archiving is unavailable. No RAW archive format bakes the live develop stack, and every format copies the matching XMP sidecar unchanged so edit information remains external.
- Added independent RAW archive location settings: an `Archive` sub-folder beside each source, a separate archive root mirroring the main ingest folder structure, or a destination chosen for each batch. The selected import destination is now retained as the default source root for mirrored archives.
- C2PA-protected RAW archives now warn before producing unsigned files when no signing identity is configured. With an identity in Settings → Signing, archives receive a new non-editorial signature and retain the signed RAW as their parent ingredient.
- Added Advanced Export for reviewing a queue before export, with per-image HDR / SDR status, an encoded preview, output dimensions, estimated file size, and an export-settings summary.
- Added separate SDR and HDR format, quality, and target-gamut controls, plus TIFF compression and same-folder, standard export-folder, or custom subfolder destinations.
- Added long-edge resolution limits, quality settings down to 10%, source-to-output dimension and file-size comparisons, and a pointer-targeted 100% side-by-side reference and encoded-export loupe to Advanced Export.
- Added Adaptive HDR JPEG output with an SDR-compatible base image and ISO HDR gain map, and expanded HDR detection to recognize gain-map JPEG and HEIF images without decoding their pixels.
- Added a contextual RAW conversion command for producing 16-bit-per-channel Rec. 2020 PQ JPEG XL masters with either Camera RAW or Linear RAW decoding.

### Film emulation

- Added a Film Emulation section with Grain, Halation, Bloom, Vignette, and Edge Blur on a shared 0–100 amount scale, rendered in the Metal edit pipeline and mirrored in the scopes shader.
- Made Vignette bidirectional to match Camera Raw, from -100 (darken) to +100 (brighten), and fixed slider clamping that silently zeroed negative values.
- Strengthened the grain response so its texture is visible at moderate amounts.
- Persisted film settings in Photo Agent's private XMP namespace and carried them through Develop templates, copy/paste, preview rendering, scopes, and exported images.

### Develop, previews, and scopes

- Added per-slider visibility controls for the optional Develop adjustments, grouped by section, so the inspector can be trimmed to the controls actually in use.
- Added reordering of the major Develop sections (Color, Exposure, Detail, Tone Curve, HSL, Anonymizer, Film Emulation), with unknown or newly added sections placed safely on upgrade.
- Unified slider hiding and section reordering into one interface and moved it into its own Develop Sliders settings tab.
- Added multi-pass rendering so stacked anonymizer layers redact in their configured layer order.
- Added layer renaming and grouped the new-layer launchers more clearly.
- Fixed rounded-rectangle mask feathering and made the Corner Radius control update the mask preview live.
- Removed the crop-handle padding once a crop is confirmed, so cropped images use the full preview pane, and ordered the crop aspect-ratio menu from widest landscape to tallest portrait.
- Raised the maximum Develop preview zoom to 4000%.
- Added a Detail section with Sharpness, Clarity, and Dehaze controls to both Develop and the metadata panel, including per-section mute and reset behavior.
- Persisted detail adjustments as Camera Raw-compatible XMP fields and carried them through Develop templates, edit copy/paste, preview rendering, scopes, and exported images.
- Made sharpening responsive to the preview pixel footprint so it remains visible at fit-to-view while retaining full-resolution behavior at 100% and on export.
- Preserved target resolution for tightly cropped thumbnails and full-screen previews by decoding enough source pixels before applying the crop.
- Moved blocking full-screen, Develop, clean-feed, and embedded RAW preview decoding onto dedicated queues to reduce navigation and preview stalls.
- Kept highly saturated samples inside the physical spectral locus in the CIE chromaticity scope instead of dropping them or folding the plotted envelope inward.
- Kept Metal scopes responsive after their render loop becomes idle, including on-demand redraws when scope settings or source images change.
- Shared live Settings state with the main window so output-gamut and original-thumbnail changes take effect immediately, and improved panning in zoomed full-screen HDR images.

### Metadata and location

- Added Sublocation, Province/State, Instructions, and Source to the IPTC model, parsing, sidecars, XMP, templates, preset variables, Import, FTP upload, and the metadata panel.
- Made the metadata editor's visible IPTC fields configurable from Settings.
- Added a "Use current location" button to the GPS section for stamping coordinates from the Mac's current location.
- Fixed metadata overlays being refused on rendered TIFFs whose retained camera Make tag made the write engine misclassify them as RAW.

### Import and geocoding

- Reorganized Import into clearer Import Name, Source, and Destinations sections, with primary and additional-copy destinations shown together and conflict, verification, and metadata controls moved under Advanced Options.
- Added menus for reusing existing folders that match the import date, including per-capture-date folder selection when sorting an import by date.
- Replaced remembered import fingerprints with on-disk duplicate checks across matching same-date destination folders, requiring matching file name, size, and a quick content checksum before a photo is skipped.
- Staged imported files beside their destination before atomically promoting them, so cancellation, verification failures, and overwrite errors do not leave partial files or destroy an existing destination.
- Hardened import and folder-name validation against invalid or escaping paths, and made FTP cancellation, timeouts, and C2PA upload-signing failures stop cleanly instead of continuing with an incomplete batch.
- Switched online reverse geocoding to MapKit while retaining localized city and country results and the existing offline GeoNames option.

### Browser, files, sync, and reliability

- Decoupled face detection and clustering from the active browser folder and main UI, so an in-progress scan no longer blocks folder navigation or takes over the face bar after switching folders.
- Added active face-scan progress and cancellation to Activity, plus completed and cancelled scan history with processed and failed-photo counts.
- Kept failed face-detection images eligible for a later incremental scan instead of incorrectly marking them as completed.
- Moved Photo Agent metadata and XMP sidecars together with rejected images, including collision-safe renaming and rollback if any part of the move fails.
- Presented image deletion confirmation in the active window, including the full-screen viewer, so keyboard-initiated deletion no longer appears to freeze behind another window.
- Reported Trash failures instead of silently ignoring them, retained files that could not be trashed, and refreshed thumbnail, full-screen, and C2PA validation caches immediately after successful deletion.
- Stored security-scoped bookmarks with recent and favorite folders and kept one balanced access claim per root, so remembered folders keep working across launches without repeated permission prompts.
- Limited gain-map HDR expansion to the JPEG and HEIF containers that actually carry one, so direct PQ/HLG files load without it.
- Preserved recent folders across path spelling and normalization differences, and kept expansion state independent for overlapping favorite-folder trees.
- Kept full-screen culling moving to the nearest surviving image when a rating or label change removes the current image from the active filter.
- Dismissed the full-screen window before opening Develop so focus and keyboard input transfer reliably to the editor.
- Added Teams and Watermarks to the master iCloud sync switch and exposed Teams as its own sync category.
- Moved the primary Sparkle update feed to GitHub and added a separately hosted fallback feed for more reliable in-app update checks.

## 2.1.2 — 2026-07-14

### Highlights

- Added click-to-select AI masks for individual people and foreground objects, with Auto, Person, and Object targeting plus black-point, white-point, and blur refinement controls.
- Added reusable Develop templates for saving and applying global edits, crops, masks, and watermarks, with optional crop inclusion and keyboard shortcut slots.
- Expanded analytic masks from ellipses to adjustable rounded rectangles while preserving an ACR-compatible circular-gradient fallback, and condensed layer creation into one 2×2 thumbnail.
- Improved Develop interaction with more accurate feathering and mask previews, Space-bar panning, Shift-constrained brush strokes, global reset, and Command-W layer removal.
- Added automatic folder-change refresh and improved thumbnail, orientation, metadata, full-screen preview, and scope cache responsiveness.

### AI and local masks

- Added a unified AI mask tool that selects the individual person or foreground object under the click instead of returning every detected instance.
- Added Auto, Person, and Object target modes, with Auto preferring the dedicated person model before falling back to foreground-object detection.
- Added non-destructive black-point, white-point, and blur controls for cleaning uneven confidence mattes and softening brittle contours; refinements persist in Photo Agent's private XMP metadata without rewriting the stored PNG.
- Added rounded-rectangle rendering to ellipse masks through a Corner Radius control. ACR continues to receive and render the standard ellipse fallback while Photo Agent restores the custom shape.
- Reworked the new-layer control into four compact launchers—ellipse, AI mask, brush, and watermark—within the footprint of one layer thumbnail.
- Improved analytic and brush feather profiles, red coverage overlays, monochrome mask previews, scopes, and export rendering so mask coverage stays consistent across views.
- Added Shift-constrained horizontal and vertical brush strokes, clearer anonymizer toggles, and cursor-aware placement for newly created masks.

### Develop templates and controls

- Added Develop templates that can capture global adjustments, crops, local masks, layer order, and watermarks while preserving image-specific decoder and as-shot white-balance state when applied.
- Added Develop template management in Settings, an in-editor keyboard-navigable palette, optional crop inclusion, and assignable shortcut slots.
- Added Command-W removal for the selected mask or watermark layer and a dedicated reset for global adjustments.
- Added Space-bar hand-tool panning, shared nearest-neighbor preview scaling, and automatic filmstrip centering on the selected image after initial layout.
- Improved deletion focus retention and kept the selected image stable through browser and Develop workflow updates.

### Browser refresh and performance

- Added folder and sidecar monitoring so visible browser contents refresh automatically when files change on disk.
- Removed speculative full-screen preview generation from browser loading and bounded concurrent orientation reads to reduce unnecessary work.
- Improved thumbnail generation, caching, cancellation, and collection-view reuse for smoother browsing during rapid navigation.
- Improved metadata loading and invalidation of full-screen preview and scope caches when the underlying image or edits change.
- Refactored browser filter evaluation into a shared context to avoid repeated work across large folders.

## 2.1.1 — 2026-07-11

### Highlights

- New Metadata Review view makes it fast to compare and edit IPTC metadata across a filtered folder, with at-a-glance validation and enlarged thumbnail previews on hover.
- Added GPS-powered template variables for coordinates and reverse-geocoded place information.
- Expanded culling and editing shortcuts with filmstrip rating badges, number-key ratings in Develop, and middle-click copying of develop settings.

### Metadata Review

- Added Metadata Review to the main toolbar view switcher: a scrollable folder-wide list with thumbnails and every editable IPTC field laid out for quick comparison.
- Added inline metadata editing in review rows, including multi-line text and comma-separated Keywords / Person Shown values, using the existing pending-sidecar and history workflow.
- Added red and amber field borders for missing required and warning metadata, respectively.
- Added configurable minimum lengths for Headline and Description (defaulting to 10 and 30 characters), shared by Metadata Review, browser completeness filtering, and FTP upload validation.
- Added delayed, enlarged thumbnail previews on hover to make people and image content easier to identify while reviewing metadata.
- Kept search, rating, colour-label, sort, completeness, and missing-field filters available in Metadata Review, so the list can be narrowed to only the relevant photos.

### Editing and workflow improvements

- Added GPS coordinate and reverse-geocoded city, country, and location variables for metadata templates.
- Unified the metadata-pane and template-editor variable lists so every supported variable is available consistently from one shared catalog.
- Added 1–5 rating shortcuts in Develop and rating badges to the edit filmstrip.
- Added middle-click copying of develop settings from a filmstrip image.
- Added a nine-part composition grid to the crop overlay.
- Added a collapsible scopes display.
- Preserved Camera Raw settings while HDR mode is active.
- Separated SDR output tone mapping from local-adjustment LUT processing for more consistent rendering.
- Reduced main-thread stalls and redundant preview reloads while browsing and editing.

## 2.1.0 — 2026-07-10

### Highlights

- Sports lens is now enabled, with a confirm-before-write review workflow for jersey numbers, bibs, team sheets, and player claims.
- New freeform brush masks for local edits, including paint / erase controls, red mask coverage preview, persistent brush settings, and XMP round-tripping.
- New watermark layer system with a PNG watermark library, Metal compositing, crop-aware placement, and iCloud-backed storage.
- New anonymizer controls combine distortion, blur, and mosaic for global and mask-based redaction.
- Browser and editing workflows are smoother: split/tabbed browser panes, improved thumbnail spacing, keyboard-driven sports review, and compact edit controls.
- Card import is more flexible, with date-folder skipping, split-shoot subfolders, slow-card thumbnail fallback, and already-imported photo detection.

### Sports lens

- Added a safety-first sports tagging model where detected numbers are stored as reviewable claims instead of silently renaming face groups.
- Added Confirm, Reject, Home / Away assignment, drag-to-person binding, and manual number correction for detected jersey or bib numbers.
- Confirmed sports claims write metadata only while the Sports lens is active; rejected claims stay rejected.
- Added auto-confirm only when an independently identified face agrees with the roster-resolved number.
- Added support for individual-event bib mode, single-team matches, home / away kit colours, and team sport categorisation.
- Added number-crop thumbnails in review rows so photographers can quickly verify ambiguous digits.
- Added team sheet naming from the face-group menu and surfaced Teams management in Settings.
- Improved sports overlay alignment with cropped images and labelled number-derived face groups.

### Brush masks and anonymizer

- Added brush-mask data model, ACR-style `Dabs` XMP read / write support, and preservation of unrecognized Adobe mask corrections to avoid data loss on save.
- Added Metal brush rasterization and compositing so exposure, colour, temperature / tint, and anonymizer adjustments work on painted regions.
- Added bare-B paint mode, brush size / hardness / flow controls, Add / Erase mode, X to toggle add / erase, and one-gesture undo for committed strokes.
- Added additive multi-stroke flow, per-mask opacity handling, symmetric soft erasing, and paste-to-other-images support for brush masks.
- Added red coverage overlay for masks and improved add-mask controls with separate radial and brush buttons.
- Expanded anonymizer redaction with resolution-relative mosaic, blur / distortion layering, and support for mask-specific temperature / tint.

### Watermarks

- Added a watermark library for PNG assets, including local storage, iCloud coordination, and dedicated management UI.
- Added GPU-composited watermark layers in the edit view, with controls for placement, scale, opacity, and visibility.
- Fixed watermark aspect and scaling when crop editing is active.

### RAW editing, previews, and browser

- Added RAW decoding settings for decode profile and decoder version.
- Added a global Density adjustment and compacted edit slider controls.
- Improved edited RAW thumbnail generation by using the real RAW pipeline, off-main finalization, decode caps, and cancellable prefetch.
- Added split / tab browser panes with a stable divider and less face-bar flicker.
- Updated the thumbnail grid to fill rows evenly.
- Added a collapsible full-screen keyboard-shortcut hint card.
- Improved cropped edit zoom rendering and full-screen orientation cache reuse.
- Fixed RAW white balance first-touch shifts and endpoint-only tone curves.
- Restored grid focus after closing the template palette.
- Kept sidebar subfolder lists in sync with changes on disk.
- Show clear placeholders while images are downloading from iCloud, rather than presenting an empty browser or missing thumbnails.

### Import and upload

- Added per-date-folder import checkboxes so individual days can be skipped before copying from a card.
- Added an option to place split shoots inside the date folder (`date / Shoot 1`, `date / Shoot 2`) instead of creating sibling date folders, and remembered that preference across sessions.
- Added automatic detection for previously imported photos using stable source fingerprints, with a toggle to skip those files even when importing to a different destination.
- Import preview thumbnails now prefetch by default, but switch to hover/on-demand loading and warn the user when card thumbnail generation takes more than 10 seconds.
- Added optional year or month/date import-folder grouping, and remember import file-type, backup-verification, and related overlay preferences.
- Added a quit warning while import, upload, or upload rendering is still running.

### Metadata and templates

- Added metadata date-format aliases and expanded template variable editing.
- Added synonym selection for structured keywords.
- Added related keywords to structured keyword lists, so choosing a Person Shown entry can also add its associated IPTC keywords.
- Improved metadata panel resizing.
- Expanded IPTC parsing / serialization coverage and metadata engine concurrency tests.

### Bug fixes and reliability

- Gated sports number-derived metadata to the Sports lens.
- Fixed cropped edit zoom rendering, RAW full-screen orientation caching, and orientation cache reuse.
- Fixed watermark scaling and aspect handling during crop workflows.
- Fixed RAW white balance first-touch shifts and endpoint-only tone curve persistence.
- Hardened C2PA PKCS#12 certificate import so malformed or incomplete signing bundles fail with clear errors instead of crashing or silently saving partial signing state.
- Made C2PA signing-certificate imports transactional, preserving the existing signing configuration if an import fails.
- Improved small safety issues across editing, metadata, and view-model code.
- Added targeted test coverage for sports tagging, watermarks, brush rendering, IPTC metadata, tone curves, thumbnail/full-screen cache behavior, and metadata concurrency.

## 2.0.1 — 2026-06-23

### Highlights

- Fixed "Remove All IPTC Metadata" leaving embedded XMP behind — IPTC and XMP are now fully stripped from JPEG, PNG, and JPEG XL files.

### Bug fixes

- **Remove All IPTC Metadata** previously cleared the IPTC block but left the embedded XMP packet intact, so descriptive fields (keywords, title, creator, headline, …) survived the operation. Fixed in the bundled SwiftExif 1.9.9 metadata engine, which now removes the XMP segment / chunk / box whenever metadata is stripped.

## 2.0.0 — 2026-06-23

### Highlights

- Native pure-Swift metadata engine replaces the ExifTool subprocess — faster, no external binary, no per-call process overhead.
- Rebuilt face recognition with a bundled on-device model and improved, fully editable face grouping — Known People suggestions, eye-aligned crops, and a dedicated Unmatched group.
- Ingest verification with dual-destination backup, plus PhotoMechanic-style cull shortcuts for faster culling sessions.
- Per-color HSL (Hue / Saturation / Density) adjustments matched to the vectorscope channels.
- CIE 1931 chromaticity scope with HDR-aware display gamut and target-gamut soft proofing.
- New app icon.

### Native metadata engine

Replaced ExifTool with **SwiftExif**, a pure-Swift in-process engine. Metadata reads and writes no longer spawn subprocesses, eliminating per-call startup cost and removing the external binary dependency.

- Mirror to both IPTC and XMP automatically on every save.
- New `{seq}` sequence variable and explicit date-format support in templates (e.g. `{date:yyyy-MM-dd}`).
- Copy and paste metadata between images.
- New **Variable Reference** menu item lists every supported template variable.
- Recent folders quick access and richer subfolder management.
- Browser search now matches IPTC metadata fields in addition to filenames.
- Option to automatically include the Job ID as a keyword during variable processing.
- Pre-upload IPTC check warns when required fields are missing before sending to FTP / SFTP.
- IPTC `CodedCharacterSet` is now correctly tagged so Nordic characters round-trip through other apps.
- All metadata-loading paths consolidated through a single overload; batch reads parallelized off the main actor.

### Camera RAW & local adjustments

- **HDR / EDR rendering** in both edit and full-screen views, with auto-detection of HDR images. The H key toggles HDR (previously Cmd+H, which conflicted with the system Hide shortcut).
- **ACR-matching mask tones** and the full set of previously-missing local adjustment sliders.
- **Per-color HSL** (Hue / Saturation / Density) below the tone curve, with hue range tuned to ±25 and widened Gaussian sigma to reduce harsh edges at the extremes.
- **Cmd+D** mutes the selected mask, or — on Global with no mask selected — mutes the global layer while keeping mask effects visible.
- As-shot white balance read directly from RAW files via `CIRAWFilter` and propagated through all rendering paths.
- RAW first-frame preview uploads straight to Metal for immediate WB and tonal feedback while the full-resolution decode continues in the background.
- Edited thumbnails update with crop preview when leaving the edit workspace; dual cache for edited vs. unedited variants.
- Metal-native viewport replaces the SwiftUI zoom path; cursor-anchored zoom in UV space.
- Tone curve edits now save and load reliably, including the 2-point endpoint-drag case.
- White balance, tint, and tone curve restore correctly from XMP sidecars on folder open and after Cmd+S render.
- Highlight desaturation tuned to reduce magenta cast at extremes.
- Reset Edits now clears CRS data in the sidecar; XMP orientation no longer mismatches after rotation.

### Content Authenticity (C2PA)

> **Experimental preview** — C2PA signing has not yet been verified end-to-end and may change, or be turned off by default, in a future release. It is intentionally kept off the headline feature list above and labelled experimental in the app.

- Sign images with C2PA content credentials. Certificate and private key storage in the macOS Keychain.
- Render-and-sign flow with detailed edit-action manifests and format-aware output folders.
- C2PA RAW edit settings persist in the XMP sidecar across restarts.
- Failed output moves now restore the C2PA backup, so signing cannot silently destroy originals.
- C2PA orientation correction fixed for rotated images.
- More C2PA metadata visible in the overlay (carried over from 1.6.9).

### Ingest & file management

- **Ingest verification** with **dual-destination backup**, so primary and backup copies are checksummed before the source is released.
- **PhotoMechanic-style cull shortcuts** for keyboard-driven culling sessions.
- Non-blocking import with a progress bar, capture-date sorting, and Move to Folder.
- Year-grouped date folders when sorting by date, with Import Title applied automatically.
- Folder drag-and-drop in the sidebar; multi-select photo drag onto a sidebar folder.
- Folder-switch race condition fixed; drag-onto-sidebar freeze (and stalls from blocking I/O on the main actor) resolved.

### Face recognition & Known People

- **Interactive Known People suggestions** with multi-face matching during metadata editing.
- **Per-embedding thumbnails** and sample management UI per known person.
- **Eye-aligned face crops** for more reliable clustering.
- New **Unmatched** faces group with right-click menu, group interactions, and direct drag-to-new-group / ungroup actions.
- Set as Key Art on face groups, scroll-to-group, and a compact face bar layout.
- Cancellation honoured in clustering hot paths; stale `featurePrintCache` entries cleared on person or embedding removal.

### Custom templates

- Custom templates folder location with JSON export and import, so template sets can be moved between machines or shared.

### Scopes & visualization

- **CIE 1931 chromaticity diagram** (Shift+4) with target gamut settings, Adobe RGB gamut, and HDR-aware display gamut indicator.
- **Gamut-clipping soft proof** in both Metal edit and browse views; toggle with the G key (previously C, which conflicted with crop).
- HSL stage added to the Metal scope pipeline; scopes update on D and M key holds; per-section mute toggles.
- CIE 1931 background pre-generated at launch and cached to disk to eliminate slow first render.
- Imaginary-color guard, dimmed sRGB gamut triangle, and corrected Y-flip in the chromaticity scope.

### FTP / SFTP upload

- Smooth upload progress, completion state, and clearly visible error reporting.
- Automatic retry with human-readable error messages.
- Pre-upload IPTC check warns about missing fields before sending.
- Upload overlay no longer shows 0 images on first open.

### Performance

- ExifTool subprocess overhead eliminated for metadata reads and writes.
- Batch metadata reads, sidecar loads, and pending-status refreshes parallelized via `TaskGroup` off the main actor.
- Browser cache rebuilds coalesced; redundant sort / filter / UI rebuilds suppressed during batch metadata loading.
- O(N²) → O(N) write path for RAW + JPEG pairs.
- O(N) → O(1) lookups in face recognition, filmstrip shift-click range selection, and import date-group grouping.
- Hierarchical face clustering uses an in-place distance matrix; lowercased `personShown` / `keywords` cached on `ImageFile` for faster search.
- `NSCache` replaces ad-hoc `Dictionary` + `NSLock` caches in face detection; cost-based cache eviction in the full-screen image cache.
- Task cancellation now propagates correctly through metadata loading, FTP, face recognition, and full-screen preview generation. Subprocesses terminate on cancellation to stop wasted work.

### UI polish

- New app icon.
- Inline color label and star rating filter bars in the toolbar.
- Persistent metadata panel width across sessions.
- Auto-scroll metadata panel; deduplicated keywords and personShown; partial values shown when batch-editing across images.
- Keyboard shortcuts settings tab.
- Licenses settings tab with attribution and full license texts for bundled components (FFmpeg, c2patool, Sparkle, SwiftExif, AuraFace).
- Bundled FFmpeg rebuilt as a minimal image-only GPL build (19 MB, down from 53 MB) with no non-redistributable components.
- Empty-state in the template palette no longer cramped.
- Sidebar chevron only appears for folders that actually have subfolders.
- Full-screen scaling-filter toggle moved to Option+S, freeing bare S for selection.
- Non-image files no longer open in the edit workspace.

### Bug fixes

- Drag-onto-sidebar freeze and main-actor I/O stalls.
- Race conditions in `FullScreenImageCache` preview generation.
- Renderer ExifTool path ignoring user settings; consolidated path resolution.
- XMP orientation mismatch and Reset Edits not clearing sidecar CRS.
- FTP upload overlay showing 0 images on first open.
- Silent metadata loss in batch export, plus cancellation support added.
- Stuck loading overlay when toggling edit preview with E.
- RAW preview aspect ratio stretch; deferred EXIF orientation reads.
- Full-screen black screen on E-key toggle.
- Zoom jump on G, image shift on D, resolution drop on slider release, and RAW draft decode.
- Display gamut not updating on settings change or HDR toggle.
- Metal chromaticity Y-flip and gamut triangles hidden by background.
- Scan cancellation leaving stale UI, silent detection errors, and missing bounds checks.
- Notification observer leak and missing-task cancellation in `BrowserViewModel`.
- Stale `featurePrintCache` entries after person or embedding removal.
- Previously-silent `try?` failures in `FaceDataStorageService` and `FTPViewModel` now log properly.
- Unsafe force casts replaced; metadata reload guarded against unsaved changes.

### Known issues

- Mask XMP compatibility with Adobe Camera Raw is exact only at **Angle = 0**. Rotated radial masks use an undocumented ACR encoding and may render differently in other tools.
- Metadata variables may not always process when the image is signed with C2PA.
- The RAW metadata overlay shows embedded metadata only; XMP-sidecar metadata is not yet listed.
