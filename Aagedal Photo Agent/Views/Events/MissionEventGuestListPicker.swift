import SwiftUI

/// Mission editor row: "Import from event…" as a live reference. The mission stores only the
/// event's id, so guests added to the event later still reach the mission's folders.
struct MissionEventGuestListPicker: View {
    @Binding var eventID: UUID?
    let missionStart: Date

    @State private var store = EventStore.shared

    /// Events nearest the mission's date first, so the one being shot is at the top.
    private var events: [PhotoEvent] {
        store.allEvents().sorted { lhs, rhs in
            let l = lhs.startDate.map { abs($0.timeIntervalSince(missionStart)) } ?? .greatestFiniteMagnitude
            let r = rhs.startDate.map { abs($0.timeIntervalSince(missionStart)) } ?? .greatestFiniteMagnitude
            if l != r { return l < r }
            return lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
        }
    }

    private var selectedEvent: PhotoEvent? {
        eventID.flatMap { store.event(byID: $0) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text("Guest List from Event")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Menu {
                    if eventID != nil {
                        Button(String(localized: "No Event")) { eventID = nil }
                        Divider()
                    }
                    if events.isEmpty {
                        Text("No events in the library yet")
                    }
                    ForEach(events.prefix(30)) { event in
                        Button {
                            eventID = event.id
                        } label: {
                            if event.id == eventID {
                                Label(event.displayName, systemImage: "checkmark")
                            } else {
                                Text(event.displayName)
                            }
                        }
                    }
                } label: {
                    Text(selectedEvent?.displayName
                         ?? (eventID == nil ? String(localized: "Import from Event…") : String(localized: "Event Not Found")))
                        .font(.caption2)
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help(String(localized: "Use an event’s guest list for this mission’s folders. The guests stay in the event; changes to the event carry through."))
            }
            if let event = selectedEvent {
                Text(String(localized: "\(EventLibraryFormatting.guestCount(event.guests.count)) suggested after the people above", comment: "Mission editor: how many event guests are added to the priority list"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else if eventID != nil {
                Text("The event was deleted, so this mission brings no guest list. Folders set up with Set Up Guest List keep theirs.")
                    .font(.caption2)
                    .foregroundStyle(.orange)
            }
        }
        .task { await store.loadIfNeeded() }
    }
}
