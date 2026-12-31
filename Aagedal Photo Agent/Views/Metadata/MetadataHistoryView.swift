import SwiftUI

struct MetadataHistoryView: View {
    let history: [MetadataHistoryEntry]
    var onRestoreToPoint: ((Int) -> Void)?
    var onRestoreOriginal: (() -> Void)?
    var onClearHistory: (() -> Void)?
    var canRestoreOriginal: Bool = true
    var provenanceSnapshots: [VariableProvenanceHistoryEntry] = []
    var onRestoreProvenanceSnapshot: ((VariableProvenanceHistoryEntry) -> Void)? = nil
    @State private var showClearHistoryConfirmation = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Editing History")
                    .font(.headline)
                Spacer()
                if !history.isEmpty, let onClearHistory {
                    Button {
                        showClearHistoryConfirmation = true
                    } label: {
                        Image(systemName: "trash")
                            .font(.caption)
                    }
                    .buttonStyle(.plain)
                    .help("Clear history")
                    .accessibilityLabel("Clear history")
                    .alert("Clear Editing History?", isPresented: $showClearHistoryConfirmation) {
                        Button("Cancel", role: .cancel) {}
                        Button("Clear History", role: .destructive) {
                            onClearHistory()
                        }
                    } message: {
                        Text("This permanently clears the saved metadata editing history for this photo.")
                    }
                }
            }

            if let onRestoreOriginal {
                Button {
                    onRestoreOriginal()
                } label: {
                    HStack {
                        Text("Original State")
                            .fontWeight(.medium)
                        Spacer()
                        Text("Before edits")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!canRestoreOriginal)
                .help(canRestoreOriginal ? "Restore the saved original metadata as a pending draft"
                    : "This older draft has no original metadata snapshot")
                .padding(.bottom, 4)
            }

            if history.isEmpty && provenanceSnapshots.isEmpty {
                Text("No changes recorded")
                    .foregroundStyle(.secondary)
                    .frame(maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        ForEach(Array(history.enumerated().reversed()), id: \.offset) { index, entry in
                            let canRestoreThroughEntry = history.suffix(from: index + 1).allSatisfy(\.isRestorable)
                            Button {
                                onRestoreToPoint?(index)
                            } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    HStack {
                                        Text(entry.displayName)
                                            .fontWeight(.medium)
                                        Spacer()
                                        Text(entry.timestamp, style: .relative)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    HStack {
                                        Text(entry.displayOldValue ?? String(localized: "(empty)", comment: "Metadata history: the field had no value"))
                                            .strikethrough()
                                            .foregroundStyle(.red)
                                        Image(systemName: "arrow.right")
                                            .font(.caption)
                                        Text(entry.displayNewValue ?? String(localized: "(empty)", comment: "Metadata history: the field had no value"))
                                            .foregroundStyle(.green)
                                    }
                                    .font(.caption)
                                }
                                .padding(6)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Restore \(entry.displayName) history point")
                            .accessibilityValue("\(entry.displayOldValue ?? String(localized: "empty")) to \(entry.displayNewValue ?? String(localized: "empty"))")
                            .accessibilityIdentifier("metadata.history.restore.\(index)")
                            .disabled(!canRestoreThroughEntry)
                            .help(canRestoreThroughEntry
                                ? "Restore to this point"
                                : "Later changes include summarized or hidden metadata and cannot be reversed safely")
                        }

                        if !provenanceSnapshots.isEmpty {
                            if !history.isEmpty {
                                Divider()
                                    .padding(.vertical, 2)
                            }
                            Text("Saved Variable Anchors")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)

                            ForEach(provenanceSnapshots.reversed()) { snapshot in
                                Button {
                                    onRestoreProvenanceSnapshot?(snapshot)
                                } label: {
                                    VStack(alignment: .leading, spacing: 3) {
                                        HStack {
                                            Text(MetadataFieldID(rawValue: snapshot.fieldKey)?.displayName ?? snapshot.fieldKey)
                                                .fontWeight(.medium)
                                            Spacer()
                                            Text(snapshot.timestamp, style: .relative)
                                                .font(.caption)
                                                .foregroundStyle(.secondary)
                                        }
                                        Text(snapshot.localizedReason)
                                            .font(.caption2)
                                            .foregroundStyle(.orange)
                                        Text(snapshot.previousText.isEmpty
                                            ? (snapshot.previousProvenance.spans.count == 1
                                                ? String(localized: "(empty with 1 variable anchor)")
                                                : String(localized: "(empty with \(snapshot.previousProvenance.spans.count) variable anchors)"))
                                            : snapshot.previousText)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(2)
                                        Text(snapshot.previousProvenance.spans.map(\.variableToken).joined(separator: "  "))
                                            .font(.system(.caption2, design: .monospaced))
                                            .foregroundStyle(.tertiary)
                                            .lineLimit(1)
                                    }
                                    .padding(6)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 6))
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .disabled(onRestoreProvenanceSnapshot == nil)
                                .help("Restore this previous text along with its tracked variable anchors")
                            }
                        }
                    }
                }
            }
            Text("Restore a history point or Original State. Restored metadata remains pending until you choose Write to Image.")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .padding()
        .frame(width: 320, height: 400)
    }
}
