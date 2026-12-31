import SwiftUI

/// Settings › Metadata › General › Color Labels: the text written to XMP Label for each
/// colour, with Photo Mechanic and Adobe Bridge presets (like Bridge's Labels preferences).
struct ColorLabelNamesSection: View {
    @State private var names: [ColorLabel: String] = ColorLabelNames.current()

    private var problem: ColorLabelNames.ValidationProblem? {
        ColorLabelNames.validationProblem(names)
    }

    private var presetSelection: Binding<ColorLabelNamePreset?> {
        Binding(
            get: { ColorLabelNames.matchingPreset(names) },
            set: { preset in
                guard let preset else { return }
                names = preset.names
                ColorLabelNames.save(names)
            }
        )
    }

    var body: some View {
        Section("Color Labels") {
            Picker("Label names", selection: presetSelection) {
                ForEach(ColorLabelNamePreset.allCases) { preset in
                    Text(verbatim: preset.displayName).tag(Optional(preset))
                }
                if ColorLabelNames.matchingPreset(names) == nil {
                    Text("Custom").tag(ColorLabelNamePreset?.none)
                }
            }
            .accessibilityIdentifier("settings.colorLabelNames.preset")

            ForEach(ColorLabelNames.namedLabels, id: \.self) { label in
                HStack(spacing: 8) {
                    RoundedRectangle(cornerRadius: 3)
                        .fill(label.color ?? .clear)
                        .frame(width: 14, height: 14)
                        .accessibilityHidden(true)
                    TextField(label.displayName, text: binding(for: label), prompt: Text(verbatim: ColorLabelNamePreset.default.name(for: label) ?? ""))
                        .textFieldStyle(.roundedBorder)
                        .accessibilityLabel(label.displayName)
                }
            }

            if let problem {
                Label(problem.message, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            }

            Label("Adobe Bridge has only five color labels. It shows Cyan, Brown and Trash, and any name it doesn't recognize, as a white label.", systemImage: "info.circle")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Text("The text written to the XMP Label field. Photo Mechanic writes color names, and Adobe Bridge writes Select, Second, Approved, Review and To Do for the first five. Labels written by either app are always recognized when reading.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .onAppear { names = ColorLabelNames.current() }
    }

    private func binding(for label: ColorLabel) -> Binding<String> {
        Binding(
            get: { names[label] ?? "" },
            set: { value in
                names[label] = value
                // Only a complete, unambiguous set is stored; until then the last valid
                // names keep being written.
                ColorLabelNames.save(names)
            }
        )
    }
}
