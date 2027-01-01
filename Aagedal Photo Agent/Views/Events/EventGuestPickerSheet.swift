import SwiftUI

/// "Add Guests From…": pick guests out of another event (usually last year's edition). The picked
/// guests go through the same copy path as drag and drop, so matching names merge and possible
/// duplicates are asked about.
struct EventGuestPickerSheet: View {
    let targetName: String
    let targetGuests: [EventGuest]
    let sourceEvents: [PhotoEvent]
    let onCancel: () -> Void
    let onAdd: (_ guests: [EventGuest], _ sourceEventID: UUID) -> Void

    @State private var sourceID: UUID?
    @State private var picked = Set<UUID>()
    @State private var searchText = ""

    private var source: PhotoEvent? {
        sourceID.flatMap { id in sourceEvents.first { $0.id == id } }
    }

    private var targetKeys: Set<String> {
        Set(targetGuests.map { EventGuestNameMatching.identityKey($0.name) })
    }

    private var visibleGuests: [EventGuest] {
        guard let source else { return [] }
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return source.guests }
        return source.guests.filter { guest in
            [guest.name, guest.role, guest.affiliation, guest.category]
                .compactMap { $0 }
                .contains { $0.localizedStandardContains(query) }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add Guests to “\(targetName)”")
                .font(.headline)
            HStack(spacing: 8) {
                Picker(String(localized: "From"), selection: $sourceID) {
                    Text("Choose an event").tag(UUID?.none)
                    ForEach(sourceEvents) { event in
                        Text(Self.label(for: event)).tag(UUID?.some(event.id))
                    }
                }
                .fixedSize()
                TextField(String(localized: "Filter guests"), text: $searchText)
                    .textFieldStyle(.roundedBorder)
            }
            if let source {
                HStack(spacing: 8) {
                    Button(String(localized: "Select All New")) {
                        let keys = targetKeys
                        picked = Set(visibleGuests.filter { !keys.contains(EventGuestNameMatching.identityKey($0.name)) }.map(\.id))
                    }
                    Button(String(localized: "Select None")) { picked = [] }
                    Spacer()
                    Text(String(localized: "\(picked.count) of \(source.guests.count) selected", comment: "Guest picker: selected guests out of the source event's guests"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .controlSize(.small)
                List(visibleGuests) { guest in
                    let alreadyHere = targetKeys.contains(EventGuestNameMatching.identityKey(guest.name))
                    Toggle(isOn: Binding(
                        get: { picked.contains(guest.id) },
                        set: { isOn in
                            if isOn { picked.insert(guest.id) } else { picked.remove(guest.id) }
                        }
                    )) {
                        HStack(spacing: 6) {
                            Text(guest.name)
                            if let detail = [guest.role, guest.affiliation].compactMap({ $0 }).first {
                                Text(detail)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 4)
                            if alreadyHere {
                                Text("Already on the list")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .toggleStyle(.checkbox)
                }
                .listStyle(.inset(alternatesRowBackgrounds: true))
            } else {
                ContentUnavailableView {
                    Label(String(localized: "Choose an Event"), systemImage: "ticket")
                } description: {
                    Text("Pick the event to copy guests from, for example last year’s edition.")
                }
                .frame(maxHeight: .infinity)
            }
            HStack {
                Spacer()
                Button(String(localized: "Cancel"), action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button(picked.count == 1 ? String(localized: "Add 1 Guest") : String(localized: "Add \(picked.count) Guests")) {
                    guard let source else { return }
                    onAdd(source.guests.filter { picked.contains($0.id) }, source.id)
                }
                .keyboardShortcut(.defaultAction)
                .disabled(picked.isEmpty || source == nil)
            }
        }
        .padding(16)
        .frame(width: 520, height: 500)
        .onAppear {
            // Last year's edition first: the event this one was duplicated from, else the newest.
            if sourceID == nil { sourceID = sourceEvents.first?.id }
        }
        .onChange(of: sourceID) { _, _ in picked = [] }
    }

    private static func label(for event: PhotoEvent) -> String {
        if let dates = EventLibraryFormatting.dateRange(for: event) {
            return "\(event.displayName) (\(dates))"
        }
        return event.displayName
    }
}
