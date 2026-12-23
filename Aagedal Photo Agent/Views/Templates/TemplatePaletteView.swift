import SwiftUI

struct TemplatePaletteView: View {
    let templates: [MetadataTemplate]
    let onApply: (MetadataTemplate, TemplateApplyMode) -> Void
    let onSaveNew: () -> Void
    var onManageTemplates: (() -> Void)? = nil
    let onDismiss: () -> Void

    @State private var selectedIndex: Int = 0
    @FocusState private var isFocused: Bool

    private var manageRowIndex: Int? {
        onManageTemplates != nil ? templates.count + 1 : nil
    }

    private var maxSelectableIndex: Int {
        manageRowIndex ?? templates.count
    }

    private var calculatedHeight: CGFloat {
        let footerChrome = onManageTemplates != nil ? 142 : 100
        let emptyHeight: CGFloat = onManageTemplates != nil ? 300 : 260
        if templates.isEmpty {
            return emptyHeight
        }
        return min(CGFloat(templates.count * 52 + footerChrome), 440)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            if templates.isEmpty {
                emptyState
            } else {
                templateList
            }
            Divider()
            saveNewButton
            if let onManageTemplates {
                Divider()
                manageTemplatesButton(action: onManageTemplates)
            }
        }
        .frame(width: 320, height: calculatedHeight)
        .background(.regularMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 12))
        .shadow(color: .black.opacity(0.2), radius: 20, x: 0, y: 10)
        .focusable()
        .focused($isFocused)
        .onAppear {
            isFocused = true
            selectedIndex = 0
        }
        .onKeyPress(.upArrow) {
            if selectedIndex > 0 {
                selectedIndex -= 1
            }
            return .handled
        }
        .onKeyPress(.downArrow) {
            // Allow selecting up to the footer actions
            if selectedIndex < maxSelectableIndex {
                selectedIndex += 1
            }
            return .handled
        }
        .onKeyPress(keys: [.return], phases: .down) { press in
            // Return replaces, Option-Return fills empty fields, Shift-Return appends.
            var modifiers: NSEvent.ModifierFlags = []
            if press.modifiers.contains(.option) { modifiers.insert(.option) }
            if press.modifiers.contains(.shift) { modifiers.insert(.shift) }
            let mode = TemplateApplyMode.from(modifiers: modifiers)
            if selectedIndex == templates.count {
                // Save button selected
                onSaveNew()
            } else if let manageRowIndex, selectedIndex == manageRowIndex, let onManageTemplates {
                onManageTemplates()
            } else if !templates.isEmpty && selectedIndex < templates.count {
                onApply(templates[selectedIndex], mode)
            }
            return .handled
        }
        .onKeyPress(characters: CharacterSet(charactersIn: "mM")) { press in
            guard let onManageTemplates,
                  press.modifiers.isDisjoint(with: [.command, .control, .option]) else {
                return .ignored
            }
            onManageTemplates()
            return .handled
        }
        .onKeyPress(characters: CharacterSet(charactersIn: ",")) { press in
            guard let onManageTemplates, press.modifiers == .command else {
                return .ignored
            }
            onManageTemplates()
            return .handled
        }
        .onKeyPress(.escape) {
            onDismiss()
            return .handled
        }
    }

    // MARK: - Header

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Label("Apply Template", systemImage: "doc.on.clipboard")
                    .font(.headline)
                Spacer()
                Button {
                    onDismiss()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close")
                .help("Close")
                .keyboardShortcut(.cancelAction)
            }
            Text("↩ replace · ⌥↩ fill empty fields · ⇧↩ append")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    // MARK: - Empty State

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "doc.on.clipboard")
                .font(.largeTitle)
                .foregroundStyle(.secondary)
            Text("No templates yet")
                .font(.headline)
                .foregroundStyle(.secondary)
            Text("Save the current metadata as a template")
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }

    // MARK: - Save New Button

    private var isSaveButtonSelected: Bool {
        selectedIndex == templates.count
    }

    private var saveNewButton: some View {
        Button {
            onSaveNew()
        } label: {
            HStack {
                Image(systemName: "plus.circle")
                Text("Save Current as Template")
                Spacer()
                if isSaveButtonSelected {
                    Image(systemName: "return")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(isSaveButtonSelected ? Color.accentColor.opacity(0.15) : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            if hovering {
                selectedIndex = templates.count
            }
        }
    }

    private func manageTemplatesButton(action: @escaping () -> Void) -> some View {
        let isSelected = manageRowIndex == selectedIndex
        return Button {
            action()
        } label: {
            HStack {
                Image(systemName: "gearshape")
                Text("Manage Templates…")
                Spacer()
                Text("M")
                    .font(.caption.monospaced())
                    .foregroundStyle(.tertiary)
                if isSelected {
                    Image(systemName: "return")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(isSelected ? Color.accentColor.opacity(0.15) : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("Open Metadata Templates in Settings (M or ⌘,)")
        .onHover { hovering in
            if hovering, let manageRowIndex {
                selectedIndex = manageRowIndex
            }
        }
    }

    // MARK: - Template List

    private var templateList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(Array(templates.enumerated()), id: \.element.id) { index, template in
                        templateRow(template, index: index)
                            .id(index)
                    }
                }
            }
            .onChange(of: selectedIndex) { _, newIndex in
                withAnimation(.easeInOut(duration: 0.15)) {
                    proxy.scrollTo(newIndex, anchor: .center)
                }
            }
        }
    }

    private func templateRow(_ template: MetadataTemplate, index: Int) -> some View {
        Button {
            // Option-click fills empty fields and Shift-click appends, matching the Return keys.
            onApply(template, .current)
        } label: {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(template.name)
                        .font(.body)
                        .foregroundStyle(.primary)
                    Text("\(template.fields.count) fields")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if let slot = template.shortcutSlot {
                    Text(KeyboardShortcutProfileRegistry.shared.templateShortcutDisplayName(slot: slot))
                        .font(.caption.monospaced())
                        .foregroundStyle(.tertiary)
                }
                if index == selectedIndex {
                    Image(systemName: "return")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(index == selectedIndex ? Color.accentColor.opacity(0.15) : Color.clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            if hovering {
                selectedIndex = index
            }
        }
    }
}
