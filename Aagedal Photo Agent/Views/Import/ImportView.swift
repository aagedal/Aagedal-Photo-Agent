import SwiftUI

struct ImportView: View {
    @Bindable var viewModel: ImportViewModel
    var templates: [MetadataTemplate]
    var thumbnailService: ThumbnailService
    /// Maximum height for the sheet (and the split-editor sub-sheet), so they don't
    /// span the full window height. `nil` leaves the height unconstrained.
    var maxSheetHeight: CGFloat?
    var onDismiss: () -> Void

    @State private var showAdditionalFields = false
    @State private var showAdvancedOptions = false
    /// Date group currently being edited in the shoot-split sheet.
    @State private var splitTarget: ImportDateGroup?
    @State private var prefetchImportThumbnails = true
    @State private var showSlowThumbnailWarning = false

    var body: some View {
        VStack(spacing: 0) {
            switch viewModel.importPhase {
            case .copying, .applyingMetadata:
                progressContent
            case .complete, .cancelled:
                completionContent
            default:
                formContent
            }
        }
        .frame(minWidth: 680, minHeight: 480)
        .frame(maxHeight: maxSheetHeight)
        .alert("Thumbnail previews are slow", isPresented: $showSlowThumbnailWarning) {
            Button("OK") { }
        } message: {
            Text("Generating previews from this card is taking more than 10 seconds. Import can continue normally; thumbnails will load only when you hover a preview strip.")
        }
        .alert(
            "Confirm overwrite",
            isPresented: Binding(
                get: { viewModel.overwritePreflight != nil },
                set: { if !$0 { viewModel.cancelOverwritePreflight() } }
            ),
            presenting: viewModel.overwritePreflight
        ) { preflight in
            Button("Cancel", role: .cancel) {
                viewModel.cancelOverwritePreflight()
            }
            Button("Replace \(preflight.totalCollisionCount) existing files", role: .destructive) {
                viewModel.confirmOverwritePreflight()
            }
        } message: { preflight in
            let backupRoot = preflight.backupRoot?.path ?? "Not configured"
            Text(
                "Destination: \(preflight.primaryCollisionCount) existing files\n"
                    + "\(preflight.primaryRoot.path)\n\n"
                    + "Additional copy: \(preflight.backupCollisionCount) existing files\n"
                    + backupRoot
                    + "\n\nNo destination files will be changed unless you confirm."
            )
        }
    }

    // MARK: - Form Content

    @ViewBuilder
    private var formContent: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Import Photos")
                    .font(.title2.bold())
                    .accessibilityIdentifier("import.workspace")

                importNameSection
                sourceSection
                destinationSection
                dateSortingSection
                fileTypeSection
                autoDraftSection
                advancedOptionsSection

                if let error = viewModel.errorMessage {
                    Text(error)
                        .foregroundStyle(.red)
                        .font(.caption)
                }
            }
            .padding()
        }

        Divider()
        formFooter
    }

    // MARK: - Import Setup

    @ViewBuilder
    private var importNameSection: some View {
        GroupBox("Import Name") {
            VStack(alignment: .leading, spacing: 8) {
                TextField("Import Title", text: $viewModel.configuration.importTitle)
                    .textFieldStyle(.roundedBorder)

                Text(viewModel.sortByDate
                    ? "Optional. Added to each capture-date folder name."
                    : "Required. Used with today’s date to name the new import folder.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                if !viewModel.sortByDate {
                    let suggestions = viewModel.suggestedFoldersForCurrentImportDate()
                    if !suggestions.isEmpty {
                        HStack(spacing: 6) {
                            Image(systemName: "clock.arrow.circlepath")
                                .foregroundStyle(.secondary)
                            Text("Existing folders for \(viewModel.currentImportDateFolderName):")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Menu {
                                ForEach(suggestions, id: \.self) { folder in
                                    Button(folder.lastPathComponent) {
                                        viewModel.useSuggestedFolderForCurrentImport(folder)
                                    }
                                }
                            } label: {
                                Text("Choose Folder…")
                                    .font(.caption)
                            }
                            .menuStyle(.borderlessButton)
                            .fixedSize()
                        }
                    } else if viewModel.isScanningPreviousImportFolders {
                        HStack(spacing: 6) {
                            ProgressView()
                                .controlSize(.mini)
                            Text("Looking for existing folders with this date…")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                if !viewModel.configuration.importTitle.trimmingCharacters(in: .whitespaces).isEmpty {
                    HStack(spacing: 4) {
                        Image(systemName: "folder.badge.plus")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(viewModel.sortByDate
                            ? "The title will be included in each new date folder."
                            : "New folder: \(viewModel.configuration.destinationFolderName)")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private var sourceSection: some View {
        GroupBox("Source — Memory Card or Folder") {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    if let sourceURL = viewModel.configuration.sourceURL {
                        Image(systemName: "folder.fill")
                            .foregroundStyle(.secondary)
                        Text(sourceURL.path)
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .foregroundStyle(.primary)
                    } else {
                        Text("No memory card or folder selected")
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Choose Card or Folder…") {
                        viewModel.selectSource()
                    }
                }

                if viewModel.importPhase == .scanning {
                    sourceScanStatus(
                        title: "Scanning source folder…",
                        progress: viewModel.sourceScanProgress,
                        includesWAVCount: false
                    )
                } else if !viewModel.allSourceImages.isEmpty {
                    Text("\(viewModel.allSourceImages.count) supported images found across selected sources")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if viewModel.importPhase != .scanning, let notice = viewModel.ignoredSourceFilesNotice {
                    Label(notice, systemImage: "info.circle")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if let notice = viewModel.crossSourceDuplicatesNotice {
                    Label(notice, systemImage: "square.on.square")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                // When not sorting into per-date folders, the date rows (and their
                // strips) are hidden, so offer a single preview of the whole import.
                if !viewModel.sortByDate && !viewModel.filteredSourceFiles.isEmpty {
                    ImportThumbnailStripView(
                        files: viewModel.filteredSourceFiles,
                        captureTimes: [:],
                        thumbnailService: thumbnailService,
                        prefetchThumbnails: prefetchImportThumbnails,
                        onPrefetchTimeout: handleSlowThumbnailPrefetch
                    )
                    .padding(.top, 2)
                }

                Divider()

                VStack(alignment: .leading, spacing: 6) {
                    Text("Second Card or Media Source")
                        .font(.subheadline.weight(.medium))

                    HStack {
                        if let sourceURL = viewModel.configuration.voiceMemoSourceURL {
                            Image(systemName: "waveform.badge.mic")
                                .foregroundStyle(.secondary)
                            Text(sourceURL.path)
                                .lineLimit(1)
                                .truncationMode(.middle)
                        } else {
                            Text("Optional: add another RAW/JPEG card or a card containing WAV files")
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if viewModel.configuration.voiceMemoSourceURL != nil {
                            Button("Change…") { viewModel.selectVoiceMemoSource() }
                            Button {
                                viewModel.clearVoiceMemoSource()
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundStyle(.secondary)
                            }
                            .buttonStyle(.plain)
                            .help("Remove second media source")
                            .accessibilityLabel("Remove second media source")
                        } else {
                            Button("Choose Second Source…") {
                                viewModel.selectVoiceMemoSource()
                            }
                        }
                    }

                    if viewModel.isDiscoveringVoiceMemoSource {
                        sourceScanStatus(
                            title: "Scanning second source…",
                            progress: viewModel.voiceMemoSourceScanProgress,
                            includesWAVCount: true
                        )
                    } else if viewModel.isScanningVoiceMemoSource {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.mini)
                            Text("Analyzing image and voice-memo matches…")
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    } else if let report = viewModel.voiceMemoAssociationReport {
                        let selectedMatches = viewModel.selectedVoiceMemoAssociations.count
                        let selectedMemos = viewModel.selectedVoiceMemoCount
                        Text("\(selectedMemos) voice memo\(selectedMemos == 1 ? "" : "s") matched to \(selectedMatches) selected photo\(selectedMatches == 1 ? "" : "s")"
                             + (report.ambiguous.isEmpty ? "" : " · \(report.ambiguous.count) ambiguous and skipped")
                             + (report.orphanMemoURLs.isEmpty ? "" : " · \(report.orphanMemoURLs.count) orphaned"))
                            .font(.caption)
                            .foregroundStyle(report.ambiguous.isEmpty ? Color.secondary : Color.orange)
                    } else if viewModel.configuration.voiceMemoSourceURL != nil,
                              viewModel.voiceMemoSourceFiles.isEmpty {
                        Text("No supported images or WAV files were found on this source.")
                            .font(.caption)
                            .foregroundStyle(.orange)
                    }

                    Text("RAW and JPEG files on both sources follow the File Types choice below. A WAV may be on either source; it must share an exact capture identity with an image on that source, have the same stem, and cannot predate the exposure. There is no maximum recording delay.")
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func sourceScanStatus(
        title: String,
        progress: ImportSourceDiscoveryProgress,
        includesWAVCount: Bool
    ) -> some View {
        HStack(alignment: .top, spacing: 10) {
            ProgressView()
                .controlSize(.small)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.caption.weight(.semibold))
                Text(sourceScanProgressText(progress, includesWAVCount: includesWAVCount))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .contentTransition(.numericText())
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
        .overlay {
            RoundedRectangle(cornerRadius: 8)
                .stroke(Color.accentColor.opacity(0.25), lineWidth: 1)
        }
        .accessibilityElement(children: .combine)
    }

    private func sourceScanProgressText(
        _ progress: ImportSourceDiscoveryProgress,
        includesWAVCount: Bool
    ) -> String {
        let files = "\(progress.discoveredFileCount) file\(progress.discoveredFileCount == 1 ? "" : "s") found so far"
        let images = "\(progress.supportedImageCount) supported image\(progress.supportedImageCount == 1 ? "" : "s")"
        guard includesWAVCount else { return "\(files) · \(images)" }
        let wavs = "\(progress.wavFileCount) WAV file\(progress.wavFileCount == 1 ? "" : "s")"
        return "\(files) · \(images) · \(wavs)"
    }

    // MARK: - Destination Section

    @ViewBuilder
    private var destinationSection: some View {
        GroupBox("Destinations") {
            VStack(alignment: .leading, spacing: 10) {
                Text("Primary Destination Root")
                    .font(.subheadline.weight(.medium))

                HStack {
                    Image(systemName: "folder.fill")
                        .foregroundStyle(.secondary)
                    Text(viewModel.configuration.destinationBaseURL.path)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .foregroundStyle(.primary)
                    Spacer()
                    Button("Change…") {
                        viewModel.selectDestinationBase()
                    }
                }

                Text("This is the parent folder. New date and import folders are created inside it.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Divider()

                if let backup = viewModel.configuration.backupDestination {
                    HStack {
                        Image(systemName: "externaldrive.fill")
                            .foregroundStyle(.secondary)

                        VStack(alignment: .leading, spacing: 2) {
                            Text("Additional Copy")
                                .font(.subheadline.weight(.medium))
                            Text(backup.url.path)
                                .font(.caption)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .foregroundStyle(.secondary)
                        }

                        Spacer()

                        Button("Change…") {
                            viewModel.selectBackupDestination()
                        }

                        Button {
                            viewModel.clearBackupDestination()
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Remove additional copy destination")
                        .accessibilityLabel("Remove additional copy destination")
                    }

                    Toggle("Verify additional copy after writing", isOn: Binding(
                        get: { viewModel.configuration.backupDestination?.verifyAfterWrite ?? true },
                        set: {
                            viewModel.configuration.backupDestination?.verifyAfterWrite = $0
                            AppDefaults.store.set($0, forKey: UserDefaultsKeys.importBackupVerifyAfterWrite)
                        }
                    ))
                    .controlSize(.small)
                    .disabled(viewModel.configuration.verificationMode == .off)
                } else {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Additional Copy")
                                .font(.subheadline.weight(.medium))
                            Text("Optionally copy the import to a second drive or NAS.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }

                        Spacer()

                        Button {
                            viewModel.selectBackupDestination()
                        } label: {
                            Image(systemName: "plus")
                        }
                        .help("Add an additional copy destination")
                        .accessibilityLabel("Add an additional copy destination")
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - Date Sorting Section

    @ViewBuilder
    private var dateSortingSection: some View {
        GroupBox("Sort by Capture Date") {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Toggle("Sort files into per-date folders", isOn: $viewModel.sortByDate)
                    Spacer()
                    if viewModel.isScanningDates {
                        ProgressView()
                            .controlSize(.small)
                    } else if viewModel.sortByDate && viewModel.dateGroups.isEmpty && !viewModel.allSourceImages.isEmpty {
                        Button("Scan Dates") {
                            viewModel.scanCaptureDates()
                        }
                        .controlSize(.small)
                    }
                }

                if viewModel.sortByDate {
                    Picker("Group date folders", selection: $viewModel.dateFolderGrouping) {
                        ForEach(ImportDateFolderGrouping.allCases, id: \.self) { grouping in
                            Text(grouping.displayName).tag(grouping)
                        }
                    }
                    .pickerStyle(.segmented)
                    .controlSize(.small)
                    Toggle("Put split shoots in subfolders", isOn: $viewModel.splitShootsIntoSubfolders)
                        .controlSize(.small)

                    if viewModel.dateGroups.isEmpty && !viewModel.isScanningDates {
                        Text("Click \"Scan Dates\" to detect capture dates from source files.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach($viewModel.dateGroups) { $group in
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 8) {
                                    Toggle("", isOn: $group.isIncluded)
                                        .labelsHidden()
                                        .help(group.isIncluded ? "Import this date folder" : "Skip this date folder")

                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(group.dateString)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                        Text("\(group.files.count) files")
                                            .font(.caption2)
                                            .foregroundStyle(.tertiary)
                                    }
                                    .frame(width: 100, alignment: .leading)

                                    let groupingPrefix = viewModel.folderPathGroupingPrefix(for: group)
                                    if !groupingPrefix.isEmpty {
                                        Text("\(groupingPrefix)/")
                                            .font(.callout)
                                            .foregroundStyle(.secondary)
                                    }
                                    TextField("Folder name", text: $group.folderName)
                                        .textFieldStyle(.roundedBorder)
                                        .font(.callout)
                                        .onSubmit { viewModel.ensureUniqueFolderNames() }
                                        .disabled(!group.isIncluded)

                                    let folderSuggestions = viewModel.suggestedFolders(for: group)
                                    if !folderSuggestions.isEmpty {
                                        Menu {
                                            ForEach(folderSuggestions, id: \.self) { folder in
                                                Button(folder.lastPathComponent) {
                                                    viewModel.useSuggestedFolder(folder, for: group.id)
                                                }
                                            }
                                        } label: {
                                            Image(systemName: "clock.arrow.circlepath")
                                        }
                                        .menuStyle(.borderlessButton)
                                        .fixedSize()
                                        .help("Use an existing folder for this capture date")
                                        .accessibilityLabel("Use an existing folder for this capture date")
                                        .disabled(!group.isIncluded)
                                    }

                                    if group.shootFolderName != nil {
                                        Text("/")
                                            .font(.callout)
                                            .foregroundStyle(.secondary)
                                        TextField("Shoot folder", text: Binding(
                                            get: { group.shootFolderName ?? "" },
                                            set: { group.shootFolderName = $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
                                        ))
                                        .textFieldStyle(.roundedBorder)
                                        .font(.callout)
                                        .frame(width: 110)
                                        .onSubmit { viewModel.ensureUniqueFolderNames() }
                                        .disabled(!group.isIncluded)
                                    }

                                    ImportThumbnailStripView(
                                        files: group.files,
                                        captureTimes: group.captureTimes,
                                        thumbnailService: thumbnailService,
                                        prefetchThumbnails: prefetchImportThumbnails,
                                        onPrefetchTimeout: handleSlowThumbnailPrefetch
                                    )

                                    if group.files.count > 1 {
                                        Button {
                                            splitTarget = group
                                        } label: {
                                            Image(systemName: "scissors")
                                        }
                                        .buttonStyle(.borderless)
                                        .help("Split this day into multiple shoots")
                                        .accessibilityLabel("Split this day into multiple shoots")
                                        .disabled(!group.isIncluded)
                                    }

                                    if viewModel.hasSiblingGroups(group) {
                                        Button {
                                            viewModel.mergeSiblings(of: group)
                                        } label: {
                                            Image(systemName: "arrow.triangle.merge")
                                        }
                                        .buttonStyle(.borderless)
                                        .help("Merge this day’s shoots back into one folder")
                                        .accessibilityLabel("Merge this day’s shoots")
                                        .disabled(!group.isIncluded)
                                    }
                                }
                                .opacity(group.isIncluded ? 1 : 0.55)

                                // Full destination preview for this group.
                                HStack(spacing: 4) {
                                    Image(systemName: group.isIncluded ? "folder" : "nosign")
                                    Text(group.isIncluded ? viewModel.folderPathPreview(for: group) : "Skipped")
                                        .lineLimit(1)
                                        .truncationMode(.middle)
                                }
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .padding(.leading, 132)
                            }
                            .padding(.vertical, 4)
                        }

                        Text("Re-scanning dates rebuilds these groups and discards manual shoot splits.")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)

                        Text(viewModel.dateFolderGrouping.description)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .onChange(of: viewModel.sortByDate) { _, newValue in
            viewModel.refreshPreviousImportFolderSuggestions()
            if newValue && viewModel.dateGroups.isEmpty && !viewModel.allSourceImages.isEmpty {
                viewModel.scanCaptureDates()
            }
        }
        .onChange(of: viewModel.configuration.importTitle) { oldValue, newValue in
            // Keep auto-named per-date folders in sync with the title as the user types,
            // without forcing a re-scan. Manually-renamed groups are left untouched.
            viewModel.updateGroupFolderTitles(from: oldValue, to: newValue)
        }
        .sheet(item: $splitTarget) { group in
            ImportSplitEditorView(
                group: group,
                thumbnailService: thumbnailService,
                onSplit: { boundaries in
                    viewModel.splitGroup(group.id, boundaries: boundaries)
                },
                onMove: { fileURLs in
                    viewModel.splitOff(group.id, fileURLs: fileURLs)
                }
            )
            .frame(maxHeight: maxSheetHeight)
        }
    }

    // MARK: - File Type Section

    @ViewBuilder
    private var fileTypeSection: some View {
        GroupBox("File Types") {
            VStack(alignment: .leading, spacing: 8) {
                Picker("Filter", selection: Binding(
                    get: { viewModel.configuration.fileTypeFilter },
                    set: { newValue in
                        viewModel.configuration.fileTypeFilter = newValue
                        AppDefaults.store.set(newValue.rawValue, forKey: UserDefaultsKeys.importFileTypeFilter)
                        if viewModel.sortByDate {
                            viewModel.scanCaptureDates()
                        }
                    }
                )) {
                    ForEach(ImportFileTypeFilter.allCases, id: \.self) { filter in
                        Text(filter.rawValue).tag(filter)
                    }
                }
                .pickerStyle(.segmented)

                if viewModel.configuration.fileTypeFilter == .both {
                    Toggle("Create RAW and JPEG sub-folders", isOn: $viewModel.configuration.createSubFolders)
                }

                if !viewModel.allSourceImages.isEmpty {
                    let photoCount = viewModel.selectedSourceFiles.count
                    let memoCount = viewModel.selectedVoiceMemoCount
                    Text("\(photoCount) photo\(photoCount == 1 ? "" : "s")"
                         + (memoCount == 0 ? "" : " + \(memoCount) voice memo\(memoCount == 1 ? "" : "s")")
                         + " will be imported")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - After Import Section

    @ViewBuilder
    private var autoDraftSection: some View {
        GroupBox("After Import") {
            VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    Toggle(
                        "Auto Draft imported photos",
                        isOn: Binding(
                            get: { viewModel.configuration.autoDraftMode != .off },
                            set: { viewModel.configuration.autoDraftMode = $0 ? .fast : .off }
                        )
                    )

                    Text(
                        viewModel.configuration.autoDraftMode != .off
                            ? "Runs face-aware Auto Draft in the background on imported photos."
                            : ImportAutoDraftMode.off.description
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }

                Divider()

                VStack(alignment: .leading, spacing: 4) {
                    Toggle("Scan faces automatically", isOn: $viewModel.configuration.autoFaceScanAfterImport)

                    Text(autoFaceScanDescription)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var autoFaceScanDescription: String {
        guard viewModel.configuration.autoFaceScanAfterImport else {
            return "Leave face scanning manual after import."
        }
        if !CoreMLFaceEmbedder.shared.availability.isAvailable {
            return "Requires the AuraFace model (install in Settings ▸ People and Groups) to run face scanning."
        }
        if viewModel.configuration.autoDraftMode != .off {
            return "Runs Auto Draft first, then starts face scanning automatically in the background (you can name groups while it scans)."
        }
        return "Starts face scanning automatically in the background once import finishes (you can name groups while it scans)."
    }

    // MARK: - Advanced Options

    @ViewBuilder
    private var advancedOptionsSection: some View {
        GroupBox {
            DisclosureGroup(isExpanded: $showAdvancedOptions) {
                VStack(alignment: .leading, spacing: 16) {
                    conflictSection
                    verificationSection
                    metadataSection
                }
                .padding(.top, 12)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Label("Advanced Options", systemImage: "slider.horizontal.3")
                    if !showAdvancedOptions {
                        Text(advancedOptionsSummary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private var advancedOptionsSummary: String {
        let metadata = viewModel.configuration.applyMetadata ? "On" : "Off"
        return "Conflicts: \(viewModel.configuration.conflictPolicy.displayName) · Verification: \(viewModel.configuration.verificationMode.displayName) · Metadata: \(metadata)"
    }

    @ViewBuilder
    private var conflictSection: some View {
        GroupBox("File Name Conflicts") {
            VStack(alignment: .leading, spacing: 8) {
                Picker("When destination file exists", selection: $viewModel.configuration.conflictPolicy) {
                    ForEach(ImportConflictPolicy.allCases, id: \.self) { policy in
                        Text(policy.displayName).tag(policy)
                    }
                }
                .pickerStyle(.segmented)

                Text(viewModel.configuration.conflictPolicy.description)
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Toggle("Skip duplicates from previous same-day imports", isOn: $viewModel.configuration.skipPreviouslyImported)
                    .controlSize(.small)

                Text("Checks destination folders beginning with the same date, then requires a matching file name, size, and quick content checksum.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if viewModel.configuration.skipPreviouslyImported,
                   viewModel.configuration.conflictPolicy == .overwrite {
                    Text("With Overwrite, photos already imported to this same folder are copied again; ones imported elsewhere are still skipped.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - Verification Section

    @ViewBuilder
    private var verificationSection: some View {
        GroupBox("Copy Verification") {
            VStack(alignment: .leading, spacing: 8) {
                Picker("Verify each file after copy", selection: $viewModel.configuration.verificationMode) {
                    ForEach(CopyVerificationMode.allCases, id: \.self) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .pickerStyle(.segmented)

                Text(viewModel.configuration.verificationMode.description)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private var metadataSection: some View {
        GroupBox("IPTC Metadata") {
            VStack(alignment: .leading, spacing: 8) {
                Toggle("Apply metadata on import", isOn: $viewModel.configuration.applyMetadata)

                if viewModel.configuration.applyMetadata {
                    Toggle("Process {variables} per file", isOn: $viewModel.configuration.processVariables)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .help("Resolve {date}, {filename}, and other variables individually for each imported file")

                    if !templates.isEmpty {
                        HStack {
                            Text("Template:")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Menu {
                                ForEach(templates) { template in
                                    Button(template.name) {
                                        // Option fills only empty fields; Shift appends.
                                        viewModel.applyTemplate(template, mode: .current)
                                    }
                                }
                            } label: {
                                Text("Choose Template...")
                                    .font(.caption)
                            }
                            .fixedSize()
                            Text("⌥ fill empty fields · ⇧ append")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }

                    metadataFields
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private var metadataFields: some View {
        VStack(alignment: .leading, spacing: 6) {
            // Headline reuses the import title from the Destination section
            HStack(spacing: 4) {
                Text("Headline")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("(uses import title)")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text("Description")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextEditor(text: Binding(
                    get: { viewModel.configuration.metadata.description ?? "" },
                    set: { viewModel.configuration.metadata.description = $0.isEmpty ? nil : $0 }
                ))
                .font(.body)
                .padding(.horizontal, 3)
                .padding(.vertical, 6)
                .userResizableHeight(key: "import.description", defaultHeight: 68)
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(.quaternary))
            }

            VStack(alignment: .leading, spacing: 2) {
                Text("Extended Description")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextEditor(text: Binding(
                    get: { viewModel.configuration.metadata.extendedDescription ?? "" },
                    set: { viewModel.configuration.metadata.extendedDescription = $0.isEmpty ? nil : $0 }
                ))
                .font(.body)
                .padding(.horizontal, 3)
                .padding(.vertical, 6)
                .userResizableHeight(key: "import.extendedDescription", defaultHeight: 68)
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(.quaternary))
            }

            KeywordsEditor(
                label: "Keywords",
                keywords: $viewModel.configuration.metadata.keywords
            )

            KeywordsEditor(
                label: "Person Shown",
                keywords: $viewModel.configuration.metadata.personShown
            )

            KeywordsEditor(
                label: "Organisation Shown Name",
                keywords: $viewModel.configuration.metadata.organisationsShownNames
            )

            KeywordsEditor(
                label: "Organisation Shown Code",
                keywords: $viewModel.configuration.metadata.organisationsShownCodes
            )

            KeywordsEditor(
                label: "Scene Code",
                keywords: $viewModel.configuration.metadata.sceneCodes
            )

            KeywordsEditor(
                label: "Subject Code",
                keywords: $viewModel.configuration.metadata.subjectCodes
            )

            KeywordsEditor(
                label: "Media Topic",
                keywords: Binding(
                    get: { viewModel.configuration.metadata.mediaTopics.map(\.editorValue) },
                    set: { values in
                        viewModel.configuration.metadata.mediaTopics = IPTCControlledVocabularyTerm.normalizedValues(
                            values.compactMap { IPTCControlledVocabularyTerm.mediaTopic(metadataValue: $0) }
                        )
                    }
                )
            )

            KeywordsEditor(
                label: "Genre",
                keywords: Binding(
                    get: { viewModel.configuration.metadata.genres.map { $0.genreCode ?? $0.termIdentifier } },
                    set: { values in
                        viewModel.configuration.metadata.genres = IPTCControlledVocabularyTerm.normalizedValues(
                            values.compactMap { IPTCControlledVocabularyTerm.genre(metadataValue: $0) }
                        )
                    }
                )
            )

            EditableTextField(
                label: "Copyright",
                text: Binding(
                    get: { viewModel.configuration.metadata.copyright ?? "" },
                    set: { viewModel.configuration.metadata.copyright = $0.isEmpty ? nil : $0 }
                )
            )

            VStack(alignment: .leading, spacing: 2) {
                Text("Rights Usage Terms")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                TextEditor(text: Binding(
                    get: { viewModel.configuration.metadata.rightsUsageTerms ?? "" },
                    set: { viewModel.configuration.metadata.rightsUsageTerms = $0.isEmpty ? nil : $0 }
                ))
                .font(.body)
                .padding(.horizontal, 3)
                .padding(.vertical, 6)
                .userResizableHeight(key: "import.rightsUsageTerms", defaultHeight: 68)
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(.quaternary))
            }

            EditableTextField(
                label: "Web Statement of Rights",
                text: Binding(
                    get: { viewModel.configuration.metadata.webStatementOfRights ?? "" },
                    set: { viewModel.configuration.metadata.webStatementOfRights = $0.isEmpty ? nil : $0 }
                )
            )

            EditableTextField(
                label: "Digital Image GUID",
                text: Binding(
                    get: { viewModel.configuration.metadata.digitalImageGUID ?? "" },
                    set: { viewModel.configuration.metadata.digitalImageGUID = $0.isEmpty ? nil : $0 }
                )
            )

            EditableTextField(
                label: "Image Supplier Image ID",
                text: Binding(
                    get: { viewModel.configuration.metadata.imageSupplierImageID ?? "" },
                    set: { viewModel.configuration.metadata.imageSupplierImageID = $0.isEmpty ? nil : $0 }
                )
            )

            EditableTextField(
                label: "Job ID",
                text: Binding(
                    get: { viewModel.configuration.metadata.jobId ?? "" },
                    set: { viewModel.configuration.metadata.jobId = $0.isEmpty ? nil : $0 }
                )
            )

            // Digital Source Type
            VStack(alignment: .leading, spacing: 2) {
                Text("Digital Source Type")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Picker("", selection: $viewModel.configuration.metadata.digitalSourceType) {
                    Text("None").tag(nil as DigitalSourceType?)
                    ForEach(DigitalSourceType.allCases, id: \.self) { type in
                        Text(type.displayName).tag(type as DigitalSourceType?)
                    }
                }
                .labelsHidden()
            }

            VStack(alignment: .leading, spacing: 2) {
                Text("Urgency")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Picker("", selection: $viewModel.configuration.metadata.urgency) {
                    Text("None").tag(nil as Int?)
                    if let current = viewModel.configuration.metadata.urgency,
                       !(1...8).contains(current) {
                        Text("Invalid value (\(current))").tag(current as Int?)
                    }
                    ForEach(1...8, id: \.self) { urgency in
                        Text(urgency == 1 ? "1 — Most urgent" : urgency == 8 ? "8 — Least urgent" : String(urgency))
                            .tag(urgency as Int?)
                    }
                }
                .labelsHidden()
            }

            // Additional fields
            DisclosureGroup("Additional Fields", isExpanded: $showAdditionalFields) {
                VStack(alignment: .leading, spacing: 6) {
                    EditableTextField(
                        label: "Creator",
                        text: Binding(
                            get: { viewModel.configuration.metadata.creator ?? "" },
                            set: { viewModel.configuration.metadata.creator = $0.isEmpty ? nil : $0 }
                        )
                    )

                    EditableTextField(
                        label: "Creator Job Title",
                        text: Binding(
                            get: { viewModel.configuration.metadata.creatorJobTitle ?? "" },
                            set: { viewModel.configuration.metadata.creatorJobTitle = $0.isEmpty ? nil : $0 }
                        )
                    )

                    EditableTextField(
                        label: "Description Writer",
                        text: Binding(
                            get: { viewModel.configuration.metadata.descriptionWriter ?? "" },
                            set: { viewModel.configuration.metadata.descriptionWriter = $0.isEmpty ? nil : $0 }
                        )
                    )

                    EditableTextField(
                        label: "Credit",
                        text: Binding(
                            get: { viewModel.configuration.metadata.credit ?? "" },
                            set: { viewModel.configuration.metadata.credit = $0.isEmpty ? nil : $0 }
                        )
                    )

                    EditableTextField(
                        label: "Source",
                        text: Binding(
                            get: { viewModel.configuration.metadata.source ?? "" },
                            set: { viewModel.configuration.metadata.source = $0.isEmpty ? nil : $0 }
                        )
                    )

                    EditableTextField(
                        label: "Date Created",
                        text: Binding(
                            get: { viewModel.configuration.metadata.dateCreated ?? "" },
                            set: { viewModel.configuration.metadata.dateCreated = $0.isEmpty ? nil : $0 }
                        )
                    )

                    EditableTextField(
                        label: "City",
                        text: Binding(
                            get: { viewModel.configuration.metadata.city ?? "" },
                            set: { viewModel.configuration.metadata.city = $0.isEmpty ? nil : $0 }
                        )
                    )

                    EditableTextField(
                        label: "Sublocation",
                        text: Binding(
                            get: { viewModel.configuration.metadata.sublocation ?? "" },
                            set: { viewModel.configuration.metadata.sublocation = $0.isEmpty ? nil : $0 }
                        )
                    )

                    EditableTextField(
                        label: "State / Province",
                        text: Binding(
                            get: { viewModel.configuration.metadata.provinceState ?? "" },
                            set: { viewModel.configuration.metadata.provinceState = $0.isEmpty ? nil : $0 }
                        )
                    )

                    EditableTextField(
                        label: "Country",
                        text: Binding(
                            get: { viewModel.configuration.metadata.country ?? "" },
                            set: { viewModel.configuration.metadata.country = $0.isEmpty ? nil : $0 }
                        )
                    )

                    VStack(alignment: .leading, spacing: 2) {
                        Text("Country Code")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Picker("", selection: $viewModel.configuration.metadata.countryCode) {
                            Text("None").tag(nil as String?)
                            if let current = viewModel.configuration.metadata.countryCode,
                               !ISO3166Country.isValidAlpha3(current) {
                                Text("Unknown code (\(current))").tag(current as String?)
                            }
                            ForEach(ISO3166Country.all.sorted {
                                $0.localizedName().localizedStandardCompare($1.localizedName()) == .orderedAscending
                            }) { country in
                                Text("\(country.localizedName()) (\(country.alpha3))")
                                    .tag(country.alpha3 as String?)
                            }
                        }
                        .labelsHidden()
                    }

                    EditableTextField(
                        label: "Event",
                        text: Binding(
                            get: { viewModel.configuration.metadata.event ?? "" },
                            set: { viewModel.configuration.metadata.event = $0.isEmpty ? nil : $0 }
                        )
                    )

                    EditableTextField(
                        label: "Instructions",
                        text: Binding(
                            get: { viewModel.configuration.metadata.instructions ?? "" },
                            set: { viewModel.configuration.metadata.instructions = $0.isEmpty ? nil : $0 }
                        )
                    )
                }
                .padding(.top, 4)
            }
        }
    }

    // MARK: - Footer

    @ViewBuilder
    private var formFooter: some View {
        HStack {
            if let reason = viewModel.importBlockingReason {
                Label(reason, systemImage: "info.circle")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .accessibilityLabel("Import unavailable. \(reason)")
            }

            Spacer()

            Button("Cancel") {
                viewModel.reset()
                onDismiss()
            }
            .keyboardShortcut(.cancelAction)

            Button("Import") {
                viewModel.startImport()
            }
            .accessibilityIdentifier("import.start")
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(viewModel.importBlockingReason != nil)
        }
        .padding()
    }

    // MARK: - Progress Content

    @ViewBuilder
    private var progressContent: some View {
        let backupEnabled = viewModel.configuration.backupDestination != nil
        CopyProgressView(
            title: "Copying files…",
            primaryCopied: viewModel.processedFiles,
            totalFiles: viewModel.totalFiles,
            backupCopied: backupEnabled ? viewModel.backupCopiedFiles : nil,
            backupTotal: backupEnabled ? viewModel.totalFiles : nil,
            backupFailed: viewModel.backupFailedFiles,
            verifiedCount: viewModel.verifiedFiles,
            mismatchedCount: viewModel.mismatchedFiles,
            currentFile: viewModel.currentFile,
            isApplyingMetadata: viewModel.importPhase == .applyingMetadata,
            metadataProcessed: viewModel.metadataProcessedFiles,
            metadataTotal: viewModel.metadataTotalFiles,
            onCancel: {
                viewModel.cancelImport()
            }
        )
    }

    // MARK: - Completion Content

    @ViewBuilder
    private var completionContent: some View {
        let cancelled = viewModel.importPhase == .cancelled
        let backupEnabled = viewModel.configuration.backupDestination != nil
        VStack(spacing: 12) {
            VerificationSummaryView(
                title: "Import Complete",
                succeededLabel: "imported",
                copiedFiles: viewModel.copiedFiles,
                totalFiles: viewModel.totalFiles,
                renamedFiles: viewModel.renamedFiles,
                skippedFiles: viewModel.skippedFiles,
                failedFiles: viewModel.failedFiles,
                verifiedFiles: viewModel.verifiedFiles,
                mismatchedFiles: viewModel.mismatchedFiles,
                backupCopiedFiles: viewModel.backupCopiedFiles,
                backupFailedFiles: viewModel.backupFailedFiles,
                backupEnabled: backupEnabled,
                failureRecords: viewModel.failureRecords,
                summaryLine: viewModel.importSummary,
                cancelled: cancelled
            )

            ImportEjectSourceRow(viewModel: viewModel)

            HStack(spacing: 12) {
                Button("Import More") {
                    viewModel.reset()
                }
                Button("Done") {
                    viewModel.reset()
                    onDismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
            .padding(.bottom)
        }
    }

    private func handleSlowThumbnailPrefetch() {
        guard prefetchImportThumbnails else { return }
        prefetchImportThumbnails = false
        showSlowThumbnailWarning = true
    }
}

/// Eject for the card or disk a finished import came from. Shown in the sidebar banner and on
/// the Import Complete screen; hidden when the source is on an internal disk.
struct ImportEjectSourceRow: View {
    let viewModel: ImportViewModel

    var body: some View {
        switch viewModel.sourceVolumeEjectState {
        case .ejected(let message):
            Label(message, systemImage: "checkmark.circle")
                .foregroundStyle(.secondary)
        case .failed(let message):
            VStack(spacing: 6) {
                Label(message, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                    .multilineTextAlignment(.center)
                if let volume = viewModel.ejectableSourceVolume {
                    Button("Try Ejecting \(volume.displayName) Again", systemImage: "eject") {
                        viewModel.ejectSourceVolume()
                    }
                }
            }
            .padding(.horizontal)
        case .idle, .ejecting:
            if let volume = viewModel.ejectableSourceVolume {
                Button("Eject \(volume.displayName)", systemImage: "eject") {
                    viewModel.ejectSourceVolume()
                }
                .disabled(viewModel.sourceVolumeEjectState == .ejecting)
                .help(volume.companions.isEmpty
                      ? "Safely eject the card or disk you imported from"
                      : "Safely eject \(ListFormatter.localizedString(byJoining: volume.allVolumes.map(\.name)))")
            }
        }
    }
}
