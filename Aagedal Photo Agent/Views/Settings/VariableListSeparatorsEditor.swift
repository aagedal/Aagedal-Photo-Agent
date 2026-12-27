import SwiftUI

/// Settings editor for list-variable separators (`{persons}`, `{persons:title}`,
/// `{persons:titleFirst}`, `{persons:titleAfter}`, and `{keywords}`).
struct VariableListSeparatorsEditor: View {
    @Binding var settings: VariableListSeparatorSettings
    var onChanged: (() -> Void)? = nil

    private static let samplePeople = ["Jonas Gahr Støre", "Jørgen Oksvold", "Ola Nordmann"]
    private static let sampleTitles: [String: String] = [
        VariableListSeparatorSettings.normalizedPersonKey("Jonas Gahr Støre"): "statsminister",
        VariableListSeparatorSettings.normalizedPersonKey("Jørgen Oksvold"): "innsatsleder",
        VariableListSeparatorSettings.normalizedPersonKey("Ola Nordmann"): "politimester",
    ]
    private static let sampleKeywords = ["politikk", "pressekonferanse", "Oslo"]

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Choose how list variables join multiple values. Spaces are preserved literally (for example “, ”, “; ”, “ og ”, or “ and ”).")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            // People: {persons}, {persons:title}, {persons:titleFirst}
            VStack(alignment: .leading, spacing: 6) {
                Text("People ({persons}, {persons:title}, {persons:titleFirst})")
                    .font(.caption.weight(.semibold))

                separatorRow(
                    separator: $settings.personSeparator,
                    separatorPrompt: ", ",
                    finalSeparator: $settings.personFinalSeparator,
                    finalPrompt: "Same as separator (e.g. \" og \" or \" and \")"
                )

                previewBox(lines: [
                    settings.formatPersons(Array(Self.samplePeople.prefix(2))),
                    settings.formatPersons(Self.samplePeople),
                    settings.formatPersonsTitleFirst(Array(Self.samplePeople.prefix(2)), titlesByNormalizedName: Self.sampleTitles),
                ])
            }

            Divider()

            // People with title after: {persons:titleAfter}
            VStack(alignment: .leading, spacing: 6) {
                Text("People with Title After ({persons:titleAfter})")
                    .font(.caption.weight(.semibold))

                separatorRow(
                    separator: $settings.personTitleAfterSeparator,
                    separatorPrompt: "; ",
                    finalSeparator: $settings.personTitleAfterFinalSeparator,
                    finalPrompt: "Same as separator (e.g. \" og \" or \" and \")"
                )

                Toggle(
                    "Fall back to standard people separator when no titles match",
                    isOn: $settings.personTitleAfterFallbackToPersonSeparator
                )
                .controlSize(.small)
                .font(.caption)
                .onChange(of: settings.personTitleAfterFallbackToPersonSeparator) { _, _ in onChanged?() }

                previewBox(lines: [
                    settings.formatPersonsTitleAfter(
                        Array(Self.samplePeople.prefix(2)),
                        titlesByNormalizedName: Self.sampleTitles
                    ),
                    "No titles: " + settings.formatPersonsTitleAfter(
                        Array(Self.samplePeople.prefix(2)),
                        titlesByNormalizedName: [:]
                    ),
                ])
            }

            Divider()

            // Keywords: {keywords}
            VStack(alignment: .leading, spacing: 6) {
                Text("Keywords ({keywords})")
                    .font(.caption.weight(.semibold))

                separatorRow(
                    separator: $settings.keywordSeparator,
                    separatorPrompt: ", ",
                    finalSeparator: $settings.keywordFinalSeparator,
                    finalPrompt: "Same as separator (e.g. \" og \" or \" and \")"
                )

                previewBox(lines: [
                    settings.formatKeywords(Self.sampleKeywords),
                ])
            }

            if !settings.isDefault {
                HStack {
                    Spacer()
                    Button("Reset Separators to Defaults") {
                        settings = .default
                        onChanged?()
                    }
                    .controlSize(.small)
                }
            }
        }
    }

    private func separatorRow(
        separator: Binding<String>,
        separatorPrompt: String,
        finalSeparator: Binding<String>,
        finalPrompt: String
    ) -> some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Separator")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                TextField("", text: separator, prompt: Text(separatorPrompt))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .font(.callout)
                    .frame(width: 110)
                    .help("Inserted between items (spaces preserved)")
                    .onChange(of: separator.wrappedValue) { _, _ in onChanged?() }
            }

            VStack(alignment: .leading, spacing: 3) {
                Text("Before last item (optional)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                TextField("", text: finalSeparator, prompt: Text(finalPrompt))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .font(.callout)
                    .frame(maxWidth: .infinity)
                    .help("Optional separator between the second-to-last and last item, such as \" og \" or \" and \" (spaces preserved)")
                    .onChange(of: finalSeparator.wrappedValue) { _, _ in onChanged?() }
            }
        }
    }

    private func previewBox(lines: [String]) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                Text(line)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 4))
            }
        }
    }
}
