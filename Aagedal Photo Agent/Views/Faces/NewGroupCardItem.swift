import AppKit
import SwiftUI

/// The group confirming a jersey number would create, shown in the face grid where it will
/// appear: a dashed card in the review queue's yellow with the face and the player's name.
/// It only exists while it is the open question's answer, and takes no clicks or drops.
final class NewGroupCardItem: NSCollectionViewItem {

    static let identifier = NSUserInterfaceItemIdentifier("NewGroupCardItem")

    private var hostingView: NSHostingView<NewGroupCard>?

    override func loadView() {
        view = NSView()
    }

    func configure(name: String, faceID: UUID, viewModel: FaceRecognitionViewModel) {
        let card = NewGroupCard(name: name, faceID: faceID, viewModel: viewModel)
        if let hostingView {
            hostingView.rootView = card
        } else {
            let hostingView = NSHostingView(rootView: card)
            hostingView.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(hostingView)
            NSLayoutConstraint.activate([
                hostingView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                hostingView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                hostingView.topAnchor.constraint(equalTo: view.topAnchor),
                hostingView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            ])
            self.hostingView = hostingView
        }
    }
}

private struct NewGroupCard: View {
    let name: String
    let faceID: UUID
    let viewModel: FaceRecognitionViewModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text(name)
                    .font(.system(size: 13, weight: .semibold))
                    .lineLimit(1)
                Text("New group")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 6).padding(.vertical, 1)
                    .background(Color.yellow, in: Capsule())
                Spacer(minLength: 0)
            }
            .frame(height: 20)
            Group {
                if let image = viewModel.thumbnailImage(for: faceID) {
                    Image(nsImage: image).resizable().scaledToFill()
                } else {
                    Image(systemName: "person.fill").foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(.quaternary.opacity(0.5))
                }
            }
            .frame(width: 90, height: 90)
            .clipShape(RoundedRectangle(cornerRadius: 4))
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.top, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Color.yellow.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10)
            .strokeBorder(Color.yellow, style: StrokeStyle(lineWidth: 3, dash: [8, 5])))
        .help("Confirming the number puts this face in a new group named \(name).")
        .accessibilityElement(children: .combine)
        .accessibilityLabel("New group \(name), created when the number is confirmed")
    }
}
