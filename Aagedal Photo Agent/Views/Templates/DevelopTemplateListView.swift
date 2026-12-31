import SwiftUI

struct DevelopTemplateListView: View {
    @Bindable var viewModel: DevelopTemplateViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Develop Templates")
                    .font(.headline)
                Spacer()
                Button {
                    viewModel.startEditing()
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("New develop template")
                .help("Create a develop template")
            }

            if viewModel.templates.isEmpty {
                ContentUnavailableView(
                    "No develop templates saved",
                    systemImage: "slider.horizontal.3",
                    description: Text("In Develop, press Command-T and choose Save Current as Template, or click + to create a neutral template.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(viewModel.templates) { template in
                        TemplateManagementRow(
                            name: template.name,
                            subtitle: template.summary,
                            shortcutSlot: template.shortcutSlot,
                            editAccessibilityIdentifier: "develop-template-edit-\(template.id.uuidString)",
                            trashAccessibilityIdentifier: "develop-template-trash-\(template.id.uuidString)",
                            onEdit: { viewModel.startEditing(template) },
                            onTrash: { viewModel.deleteTemplate(template) }
                        )
                    }
                }
            }

            Text("Deleted templates remain in Finder’s Trash until it is emptied.")
                .font(.caption)
                .foregroundStyle(.secondary)

            if let error = viewModel.errorMessage {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct DevelopTemplateEditorView: View {
    @Bindable var viewModel: DevelopTemplateViewModel
    @FocusState private var isTemplateNameFocused: Bool
    @AccessibilityFocusState private var isSaveErrorFocused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(viewModel.isEditingExistingTemplate ? "Edit Develop Template" : "New Develop Template")
                .font(.headline)

            TextField("Template Name", text: $viewModel.editingTemplate.name)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel("Template Name")
                .focused($isTemplateNameFocused)

            Picker("Keyboard Shortcut", selection: $viewModel.editingTemplate.shortcutSlot) {
                Text("None").tag(nil as Int?)
                ForEach(1...9, id: \.self) { slot in
                    Text(KeyboardShortcutProfileRegistry.shared.templateShortcutDisplayName(slot: slot)).tag(slot as Int?)
                }
            }
            .frame(width: 240)

            Toggle("Include crop when applying", isOn: $viewModel.editingTemplate.includesCrop)
                .toggleStyle(.checkbox)
                .help("When disabled, the destination image's existing crop is preserved.")

            LabeledContent("Included Settings", value: viewModel.editingTemplate.summary)

            if viewModel.saveError != nil {
                VStack(alignment: .leading, spacing: 8) {
                    Label("Template wasn’t saved", systemImage: "exclamationmark.triangle.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.red)
                        .accessibilityFocused($isSaveErrorFocused)
                        .accessibilityLabel(
                            AppAccessibilityAnnouncement.failure(.templateSave).spokenText
                        )

                    Text(viewModel.saveError?.recoverySuggestion ?? String(localized: "Your edits are still here."))
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    HStack {
                        Button("Retry Save") {
                            saveTemplate(isRecovery: true)
                        }
                        .keyboardShortcut(.defaultAction)

                        Button("Save as New") {
                            saveTemplateAsNew()
                        }
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.red.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
                .accessibilityElement(children: .contain)
            }

            HStack {
                Spacer()
                Button("Cancel") {
                    AccessibilityAnnouncementCenter.post(.cancellation(.templateEditing))
                    viewModel.cancelEditing()
                }
                .keyboardShortcut(.cancelAction)
                Button("Save") {
                    saveTemplate(isRecovery: false)
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(viewModel.saveError == nil ? .defaultAction : nil)
                .disabled(viewModel.editingTemplate.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding()
        .frame(minWidth: 380)
        .onAppear {
            isTemplateNameFocused = true
        }
        .onChange(of: viewModel.saveError) { _, newError in
            guard newError != nil else { return }
            DispatchQueue.main.async {
                isSaveErrorFocused = true
            }
        }
    }

    private func saveTemplate(isRecovery: Bool) {
        Task {
            switch await viewModel.saveEditingTemplate() {
            case .success:
                AccessibilityAnnouncementCenter.post(
                    isRecovery ? .recovery(.templateSaved) : .success(.templateSaved)
                )
            case .failure:
                break
            }
        }
    }

    private func saveTemplateAsNew() {
        Task {
            switch await viewModel.saveEditingTemplateAsNew() {
            case .success:
                AccessibilityAnnouncementCenter.post(.recovery(.templateSaved))
            case .failure:
                break
            }
        }
    }
}
