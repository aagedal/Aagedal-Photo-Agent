import SwiftUI
import AppKit

/// Faces the user said are not this person ("Not Thale", "No" to "Is this Ola?"). They keep
/// look-alikes from being named as the person; removing one lets such faces match again.
struct NegativeExamplesGridView: View {
    let person: KnownPerson
    let onRemove: (Set<UUID>) -> Void

    @State private var confirmRemoveAll = false

    private let columns = [GridItem(.adaptive(minimum: 44), spacing: 6)]

    private var examples: [KnownPersonNegativeExample] {
        (person.negativeExamples ?? []).sorted { $0.addedAt > $1.addedAt }
    }

    var body: some View {
        let examples = examples
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Not \(person.name)")
                    .font(.subheadline.weight(.medium))
                Spacer()
                Button("Remove All") { confirmRemoveAll = true }
                    .buttonStyle(.link)
                    .font(.caption)
                    .help("Forget every face listed here")
            }

            Text("Faces you said are someone else. Faces that look more like these than like \(person.name)'s samples aren't named \(person.name) automatically.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            LazyVGrid(columns: columns, spacing: 6) {
                ForEach(examples) { example in
                    cell(example)
                }
            }
        }
        .confirmationDialog(
            "Forget all \(examples.count) faces marked as not \(person.name)?",
            isPresented: $confirmRemoveAll
        ) {
            Button("Remove All", role: .destructive) { onRemove(Set(examples.map(\.id))) }
        } message: {
            Text("Look-alikes may then be named \(person.name) automatically again.")
        }
    }

    @ViewBuilder
    private func cell(_ example: KnownPersonNegativeExample) -> some View {
        ZStack(alignment: .topTrailing) {
            thumbnail(example)
                .frame(width: 44, height: 44)
                .clipShape(RoundedRectangle(cornerRadius: 6))
            Button {
                onRemove([example.id])
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(.white, .black.opacity(0.6))
            }
            .buttonStyle(.plain)
            .offset(x: 3, y: -3)
            .help("Forget this face")
            .accessibilityLabel("Forget this face")
        }
        .help(cellHelp(example))
    }

    @ViewBuilder
    private func thumbnail(_ example: KnownPersonNegativeExample) -> some View {
        if let data = example.thumbnailData, let image = NSImage(data: data) {
            Image(nsImage: image)
                .resizable()
                .scaledToFill()
                .accessibilityLabel("Face marked as not \(person.name)")
        } else {
            Image(systemName: "person.crop.square")
                .resizable()
                .scaledToFit()
                .foregroundStyle(.secondary)
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 6).fill(.quaternary))
                .accessibilityLabel("Face marked as not \(person.name), no picture")
        }
    }

    private func cellHelp(_ example: KnownPersonNegativeExample) -> String {
        let added = example.addedAt.formatted(date: .abbreviated, time: .shortened)
        if let source = example.sourceDescription { return String(localized: "\(source), marked \(added)") }
        return String(localized: "Marked \(added)")
    }
}
