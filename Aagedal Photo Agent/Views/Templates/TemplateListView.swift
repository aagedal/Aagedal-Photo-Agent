import SwiftUI

/// Shared row presentation for Metadata and Develop templates in Settings so both lists
/// share the same layout, shortcut badge, icon actions, tooltips, and accessibility semantics.
struct TemplateManagementRow: View {
    let name: String
    let subtitle: String
    let shortcutSlot: Int?
    let editAccessibilityIdentifier: String
    let trashAccessibilityIdentifier: String
    let onEdit: () -> Void
    let onTrash: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(name)
                    .font(.body)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if let shortcutSlot {
                Text(KeyboardShortcutProfileRegistry.shared.templateShortcutDisplayName(slot: shortcutSlot))
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
            }

            Button {
                onEdit()
            } label: {
                Image(systemName: "pencil")
                    .font(.system(size: 13))
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .help("Edit template")
            .accessibilityLabel("Edit \(name)")
            .accessibilityIdentifier(editAccessibilityIdentifier)

            Button(role: .destructive) {
                onTrash()
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 13))
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .help("Move to Trash")
            .accessibilityLabel("Move \(name) to Trash")
            .accessibilityIdentifier(trashAccessibilityIdentifier)
        }
        // Keep both native buttons available to VoiceOver and keyboard
        // navigation instead of allowing List to combine the row.
        .accessibilityElement(children: .contain)
        .accessibilityLabel(name)
    }
}

struct TemplateListView: View {
    @Bindable var viewModel: TemplateViewModel
    var onApply: ((MetadataTemplate) -> Void)? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Metadata Templates")
                    .font(.headline)
                Spacer()
                Button {
                    viewModel.startEditing()
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("New metadata template")
                .help("Create a metadata template")
            }

            if viewModel.templates.isEmpty {
                ContentUnavailableView(
                    "No metadata templates saved",
                    systemImage: "doc.on.clipboard",
                    description: Text("Click + to create one, or press Command-T in the Browser and choose Save Current as Template.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List {
                    ForEach(viewModel.templates) { template in
                        let count = template.fields.count
                        TemplateManagementRow(
                            name: template.name,
                            subtitle: count == 1 ? String(localized: "1 field") : String(localized: "\(count) fields"),
                            shortcutSlot: template.shortcutSlot,
                            editAccessibilityIdentifier: "metadata-template-edit-\(template.id.uuidString)",
                            trashAccessibilityIdentifier: "metadata-template-trash-\(template.id.uuidString)",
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
