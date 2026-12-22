import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

/// One customization surface for field order, visibility, and requirement severity. Requirement
/// state deliberately remains backed by `MetadataRequirements`, independent of whether the editor
/// field is visible.
struct RequiredMetadataFieldsSection: View {
    @Bindable var settingsViewModel: SettingsViewModel
    @State private var levels: MetadataRequirements.Levels = MetadataRequirements.load(from: AppDefaults.store)
    @State private var minimumLengths = MetadataRequirements.loadMinimumLengths(from: AppDefaults.store)
    @State private var draggingField: MetadataFieldID?
    @State private var dropInsertion: MetadataFieldDropInsertion?
    @State private var rowHeights: [MetadataFieldID: CGFloat] = [:]

    var body: some View {
        Section("Metadata Fields") {
            Text("Arrange fields once for the Metadata panel and Caption navigator. Visibility affects only the editors; Warn and Require continue to validate hidden fields. Drag rows or use the move buttons with keyboard or VoiceOver.")
                .font(.caption)
                .foregroundStyle(.secondary)

            let orderedFields = settingsViewModel.orderedIPTCMetadataFields
            ForEach(
                Array(orderedFields.enumerated()),
                id: \.element
            ) { index, field in
                fieldRow(field, at: index)
                    .opacity(draggingField == field ? 0.45 : 1)
                    .background(
                        GeometryReader { geo in
                            Color.clear
                                .onAppear { rowHeights[field] = geo.size.height }
                                .onChange(of: geo.size.height) { _, newHeight in
                                    rowHeights[field] = newHeight
                                }
                        }
                    )
                    .overlay(alignment: .top) {
                        if dropInsertion == MetadataFieldDropInsertion(target: field, edge: .above) {
                            MetadataFieldInsertionIndicator()
                                .offset(y: -4)
                        }
                    }
                    .overlay(alignment: .bottom) {
                        if dropInsertion == MetadataFieldDropInsertion(target: field, edge: .below) {
                            MetadataFieldInsertionIndicator()
                                .offset(y: 4)
                        }
                    }
                    .onDrag {
                        draggingField = field
                        return NSItemProvider(object: field.rawValue as NSString)
                    }
                    .onDrop(
                        of: [.plainText],
                        delegate: MetadataFieldDropDelegate(
                            targetField: field,
                            rowHeight: rowHeights[field] ?? 28,
                            orderedFields: orderedFields,
                            draggingField: $draggingField,
                            dropInsertion: $dropInsertion,
                            onCommitMove: { source, insertion in
                                switch insertion.edge {
                                case .above:
                                    settingsViewModel.moveIPTCMetadataField(source, before: insertion.target)
                                case .below:
                                    settingsViewModel.moveIPTCMetadataField(source, after: insertion.target)
                                }
                            }
                        )
                    )
            }

            ForEach(StructuredEditorialSection.allCases, id: \.self) { section in
                Toggle(
                    section.displayName,
                    isOn: Binding(
                        get: { !settingsViewModel.hiddenStructuredEditorialSections.contains(section) },
                        set: { settingsViewModel.setStructuredEditorialSection(section, visible: $0) }
                    )
                )
                .toggleStyle(.checkbox)
                .accessibilityIdentifier("metadata.fieldCustomization.\(section.rawValue)")
            }
            Text("These grouped fields always appear after the fields above in the Metadata panel.")
                .font(.caption)
                .foregroundStyle(.secondary)

            LabeledContent("Headline minimum length") { minimumLengthField(for: .title) }
            LabeledContent("Description minimum length") { minimumLengthField(for: .description) }
            Text("Minimum length is checked only when that field is set to Warn or Require. Set it to 0 to disable the length check.")
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack {
                Button("Reset Layout to Defaults") {
                    settingsViewModel.resetIPTCMetadataFieldOrder()
                    settingsViewModel.resetIPTCMetadataFieldVisibility()
                }

                Spacer()

                Button("Show All") {
                    settingsViewModel.hiddenIPTCMetadataFields.removeAll()
                    settingsViewModel.hiddenStructuredEditorialSections.removeAll()
                }
                .disabled(
                    settingsViewModel.hiddenIPTCMetadataFields.isEmpty
                        && settingsViewModel.hiddenStructuredEditorialSections.isEmpty
                )
            }
        }
        .onContinuousHover { phase in
            if case .active = phase, NSEvent.pressedMouseButtons == 0,
               draggingField != nil || dropInsertion != nil {
                draggingField = nil
                dropInsertion = nil
            }
        }
        .onDisappear {
            draggingField = nil
            dropInsertion = nil
        }
        // Levels and minimum lengths sync between Macs: show a synced change, and never save
        // a stale copy over it.
        .onReceive(NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification).receive(on: DispatchQueue.main)) { _ in
            reloadStoredRequirements()
        }
    }

    private func reloadStoredRequirements() {
        let storedLevels = MetadataRequirements.load(from: AppDefaults.store)
        if storedLevels != levels { levels = storedLevels }
        let storedLengths = MetadataRequirements.loadMinimumLengths(from: AppDefaults.store)
        if storedLengths != minimumLengths { minimumLengths = storedLengths }
    }

    private func fieldRow(_ field: MetadataFieldID, at index: Int) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "line.3.horizontal")
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)

            if MetadataFieldID.alwaysVisibleEditorFields.contains(field) {
                Label(field.displayName, systemImage: "lock.fill")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .help("This core field is always visible")
            } else {
                Toggle(
                    field.displayName,
                    isOn: Binding(
                        get: { settingsViewModel.isIPTCMetadataFieldVisible(field) },
                        set: { settingsViewModel.setIPTCMetadataField(field, visible: $0) }
                    )
                )
                .toggleStyle(.checkbox)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            Picker("Validation for \(field.displayName)", selection: binding(for: field)) {
                Text("Optional").tag(MetadataRequirementLevel.optional)
                Text("Warn").tag(MetadataRequirementLevel.warnOnEmpty)
                Text("Require").tag(MetadataRequirementLevel.require)
            }
            .labelsHidden()
            .frame(width: 105)
            .accessibilityLabel("Validation for \(field.displayName)")

            Button {
                settingsViewModel.moveIPTCMetadataField(field, by: -1)
            } label: {
                Image(systemName: "chevron.up")
            }
            .buttonStyle(.borderless)
            .disabled(index == 0)
            .help("Move \(field.displayName) up")
            .accessibilityLabel("Move \(field.displayName) up")

            Button {
                settingsViewModel.moveIPTCMetadataField(field, by: 1)
            } label: {
                Image(systemName: "chevron.down")
            }
            .buttonStyle(.borderless)
            .disabled(index == settingsViewModel.orderedIPTCMetadataFields.count - 1)
            .help("Move \(field.displayName) down")
            .accessibilityLabel("Move \(field.displayName) down")
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("metadata.fieldCustomization.\(field.rawValue)")
    }

    private func binding(for field: MetadataFieldID) -> Binding<MetadataRequirementLevel> {
        Binding(
            get: { levels[field] ?? .optional },
            set: { newValue in
                levels = MetadataRequirements.load(from: AppDefaults.store)
                if newValue == .optional { levels[field] = nil } else { levels[field] = newValue }
                MetadataRequirements.save(levels, to: AppDefaults.store)
            }
        )
    }

    private func minimumLengthField(for field: MetadataFieldID) -> some View {
        HStack(spacing: 8) {
            Text("Characters")
                .fixedSize(horizontal: true, vertical: false)
                .foregroundStyle(.secondary)

            TextField("Minimum length", value: Binding(
                get: { minimumLengths[field] ?? 0 },
                set: { value in
                    minimumLengths = MetadataRequirements.loadMinimumLengths(from: AppDefaults.store)
                    minimumLengths[field] = max(0, value)
                    MetadataRequirements.saveMinimumLengths(minimumLengths, to: AppDefaults.store)
                }
            ), format: .number)
            .labelsHidden()
            .frame(width: 70)
            .multilineTextAlignment(.trailing)
        }
        .fixedSize(horizontal: true, vertical: false)
    }
}

private enum MetadataFieldDropEdge: Equatable, Sendable {
    case above
    case below
}

private struct MetadataFieldDropInsertion: Equatable, Sendable {
    let target: MetadataFieldID
    let edge: MetadataFieldDropEdge
}

private struct MetadataFieldInsertionIndicator: View {
    var body: some View {
        HStack(spacing: 0) {
            Circle()
                .fill(Color.accentColor)
                .frame(width: 6, height: 6)
            Rectangle()
                .fill(Color.accentColor)
                .frame(height: 2)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private struct MetadataFieldDropDelegate: DropDelegate {
    let targetField: MetadataFieldID
    let rowHeight: CGFloat
    let orderedFields: [MetadataFieldID]
    @Binding var draggingField: MetadataFieldID?
    @Binding var dropInsertion: MetadataFieldDropInsertion?
    let onCommitMove: @MainActor @Sendable (MetadataFieldID, MetadataFieldDropInsertion) -> Void

    func dropEntered(info: DropInfo) {
        updateInsertion(info: info)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        guard draggingField != nil, let insertion = resolvedInsertion(for: info) else {
            dropInsertion = nil
            return DropProposal(operation: .cancel)
        }
        dropInsertion = insertion
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) {
        if dropInsertion?.target == targetField {
            dropInsertion = nil
        }
    }

    func performDrop(info: DropInfo) -> Bool {
        let insertion = resolvedInsertion(for: info)
        defer {
            draggingField = nil
            dropInsertion = nil
        }
        if let source = draggingField {
            guard let insertion else { return false }
            onCommitMove(source, insertion)
            return true
        }
        guard let insertion,
              let provider = info.itemProviders(for: [.plainText]).first else { return false }
        let commit = onCommitMove
        provider.loadObject(ofClass: NSString.self) { object, _ in
            guard let raw = object as? String,
                  let source = MetadataFieldID(rawValue: raw) else { return }
            Task { @MainActor in
                commit(source, insertion)
            }
        }
        return true
    }

    private func updateInsertion(info: DropInfo) {
        dropInsertion = resolvedInsertion(for: info)
    }

    private func resolvedInsertion(for info: DropInfo) -> MetadataFieldDropInsertion? {
        let edge: MetadataFieldDropEdge = info.location.y < max(1, rowHeight) * 0.5 ? .above : .below
        if let source = draggingField {
            if source == targetField {
                return nil
            }
            if let sourceIndex = orderedFields.firstIndex(of: source),
               let targetIndex = orderedFields.firstIndex(of: targetField) {
                // Suppress no-op indicators directly adjacent to the dragged row's current slot.
                if edge == .above && targetIndex == sourceIndex + 1 { return nil }
                if edge == .below && targetIndex == sourceIndex - 1 { return nil }
            }
        }
        return MetadataFieldDropInsertion(target: targetField, edge: edge)
    }
}
