import SwiftUI

struct VariableDefinition: Identifiable {
    var id: String { variable }
    let variable: String
    let category: String
    let description: String
    let example: String
}

/// Single source of truth for variables shown by both metadata and template editors.
enum VariableCatalog {
    static let categoryOrder = [
        String(localized: "Date", comment: "Template variable category"),
        String(localized: "Shortcuts", comment: "Template variable category"),
        String(localized: "Sports", comment: "Template variable category"),
        String(localized: "Event", comment: "Template variable category: variables from the folder's guest list"),
        String(localized: "Field Reference", comment: "Template variable category"),
    ]
    static let all: [VariableDefinition] = [
    // Date
    VariableDefinition(
        variable: "{date}",
        category: String(localized: "Date", comment: "Template variable category"),
        description: String(localized: "Today's date in the system's medium format."),
        example: "Jan 27, 2026"
    ),
    VariableDefinition(
        variable: "{date:yyyy-MM-dd}",
        category: String(localized: "Date", comment: "Template variable category"),
        description: String(localized: "Current date in ISO 8601 format."),
        example: "2026-01-27"
    ),
    VariableDefinition(
        variable: "{date:dd MMM yyyy}",
        category: String(localized: "Date", comment: "Template variable category"),
        description: String(localized: "Day, abbreviated month, and full year."),
        example: "27 Jan 2026"
    ),
    VariableDefinition(
        variable: "{date:dd.MM.yyyy}",
        category: String(localized: "Date", comment: "Template variable category"),
        description: String(localized: "European dot-separated date."),
        example: "27.01.2026"
    ),
    VariableDefinition(
        variable: "{date:yyyy}",
        category: String(localized: "Date", comment: "Template variable category"),
        description: String(localized: "Four-digit year only."),
        example: "2026"
    ),
    VariableDefinition(
        variable: "{date:MMMM yyyy}",
        category: String(localized: "Date", comment: "Template variable category"),
        description: String(localized: "Full month name and year."),
        example: "January 2026"
    ),
    VariableDefinition(
        variable: "{date:FORMAT}",
        category: String(localized: "Date", comment: "Template variable category"),
        description: String(localized: "Custom date using any DateFormatter pattern. Replace FORMAT with your own pattern (e.g. HH:mm, EEE dd MMM)."),
        example: "{date:EEE dd MMM} \u{2192} Mon 27 Jan"
    ),
    VariableDefinition(
        variable: "{dateCreated}",
        category: String(localized: "Date", comment: "Template variable category"),
        description: String(localized: "Date Created from metadata, date only."),
        example: "Jan 27, 2026"
    ),
    VariableDefinition(
        variable: "{dateCreated:yyyy-MM-dd}",
        category: String(localized: "Date", comment: "Template variable category"),
        description: String(localized: "Date Created with custom format. Supports any DateFormatter pattern."),
        example: "2026-01-27"
    ),
    VariableDefinition(
        variable: "{dateCreated:YYYYMMDD}",
        category: String(localized: "Date", comment: "Template variable category"),
        description: String(localized: "Date Created as year, month, and day with no separators."),
        example: "20260127"
    ),
    VariableDefinition(
        variable: "{dateCreated:DDMMYYYY}",
        category: String(localized: "Date", comment: "Template variable category"),
        description: String(localized: "Date Created as day, month, and year with no separators."),
        example: "27012026"
    ),
    VariableDefinition(
        variable: "{dateCreated:YYYY-MM-DD}",
        category: String(localized: "Date", comment: "Template variable category"),
        description: String(localized: "Date Created as year-month-day."),
        example: "2026-01-27"
    ),
    VariableDefinition(
        variable: "{dateCreated:DD-MM-YYYY}",
        category: String(localized: "Date", comment: "Template variable category"),
        description: String(localized: "Date Created as day-month-year."),
        example: "27-01-2026"
    ),
    VariableDefinition(
        variable: "{dateCaptured}",
        category: String(localized: "Date", comment: "Template variable category"),
        description: String(localized: "EXIF DateTimeOriginal, date only."),
        example: "Jan 27, 2026"
    ),
    VariableDefinition(
        variable: "{dateCaptured:yyyy-MM-dd}",
        category: String(localized: "Date", comment: "Template variable category"),
        description: String(localized: "EXIF DateTimeOriginal with custom format. Supports any DateFormatter pattern."),
        example: "2026-01-27"
    ),
    VariableDefinition(
        variable: "{dateCaptured:YYYYMMDD}",
        category: String(localized: "Date", comment: "Template variable category"),
        description: String(localized: "EXIF DateTimeOriginal as year, month, and day with no separators."),
        example: "20260127"
    ),
    VariableDefinition(
        variable: "{dateCaptured:DDMMYYYY}",
        category: String(localized: "Date", comment: "Template variable category"),
        description: String(localized: "EXIF DateTimeOriginal as day, month, and year with no separators."),
        example: "27012026"
    ),
    VariableDefinition(
        variable: "{dateCaptured:YYYY-MM-DD}",
        category: String(localized: "Date", comment: "Template variable category"),
        description: String(localized: "EXIF DateTimeOriginal as year-month-day."),
        example: "2026-01-27"
    ),
    VariableDefinition(
        variable: "{dateCaptured:DD-MM-YYYY}",
        category: String(localized: "Date", comment: "Template variable category"),
        description: String(localized: "EXIF DateTimeOriginal as day-month-year."),
        example: "27-01-2026"
    ),

    // Shortcuts
    VariableDefinition(
        variable: "{persons}",
        category: String(localized: "Shortcuts", comment: "Template variable category"),
        description: String(localized: "Formatted list of all Person Shown names using your list separator settings. Reads from the current editing state."),
        example: "Jonas Gahr Støre, Jørgen Oksvold"
    ),
    VariableDefinition(
        variable: "{persons:title}",
        category: String(localized: "Shortcuts", comment: "Template variable category"),
        description: String(localized: "Titles only from Person Names (without person names). People without a title are skipped."),
        example: "statsminister, innsatsleder"
    ),
    VariableDefinition(
        variable: "{persons:titleFirst}",
        category: String(localized: "Shortcuts", comment: "Template variable category"),
        description: String(localized: "Person Shown names with each person's optional title from Person Names placed before the name."),
        example: "statsminister Jonas Gahr Støre, innsatsleder Jørgen Oksvold"
    ),
    VariableDefinition(
        variable: "{persons:titleAfter}",
        category: String(localized: "Shortcuts", comment: "Template variable category"),
        description: String(localized: "Person Shown names with each person's optional title placed after the name (semicolon-separated by default; customizable in Settings → Metadata → Variables)."),
        example: "Jonas Gahr Støre, statsminister; Jørgen Oksvold, innsatsleder"
    ),
    VariableDefinition(
        variable: "{keywords}",
        category: String(localized: "Shortcuts", comment: "Template variable category"),
        description: String(localized: "Formatted list of all keywords from the current editing state using your list separator settings."),
        example: "landscape, sunset, mountains"
    ),
    VariableDefinition(
        variable: "{voiceMemoTranscript}",
        category: String(localized: "Shortcuts", comment: "Template variable category"),
        description: String(localized: "Saved text from the transcript for this photo's exact associated WAV. Use a compatible free-text destination such as Description, Extended Description, Headline, or Instructions. Missing transcripts or changed audio blocks the complete batch before writing."),
        example: String(localized: "The approved spoken caption")
    ),
    VariableDefinition(
        variable: "{gps}",
        category: String(localized: "Shortcuts", comment: "Template variable category"),
        description: String(localized: "GPS latitude and longitude from the current metadata in decimal degrees."),
        example: "59.913900, 10.752200"
    ),
    VariableDefinition(
        variable: "{latitude}",
        category: String(localized: "Shortcuts", comment: "Template variable category"),
        description: String(localized: "GPS latitude from the current metadata in decimal degrees."),
        example: "59.913900"
    ),
    VariableDefinition(
        variable: "{longitude}",
        category: String(localized: "Shortcuts", comment: "Template variable category"),
        description: String(localized: "GPS longitude from the current metadata in decimal degrees."),
        example: "10.752200"
    ),
    VariableDefinition(
        variable: "{gps:city}",
        category: String(localized: "Shortcuts", comment: "Template variable category"),
        description: String(localized: "City reverse-geocoded from the current GPS coordinates using the configured online or offline lookup."),
        example: "Oslo"
    ),
    VariableDefinition(
        variable: "{gps:country}",
        category: String(localized: "Shortcuts", comment: "Template variable category"),
        description: String(localized: "Country reverse-geocoded from the current GPS coordinates using the configured place-name language."),
        example: "Norway"
    ),
    VariableDefinition(
        variable: "{filename}",
        category: String(localized: "Shortcuts", comment: "Template variable category"),
        description: String(localized: "Filename of the selected image without its file extension."),
        example: "IMG_4023"
    ),
    VariableDefinition(
        variable: "{initials}",
        category: String(localized: "Shortcuts", comment: "Template variable category"),
        description: String(localized: "Your initials, set in Settings → Metadata → Variable Processing. Empty if unset. Works in keywords too, e.g. {initials}{date:yyMMdd}."),
        example: "TA"
    ),
    VariableDefinition(
        variable: "{seq}",
        category: String(localized: "Shortcuts", comment: "Template variable category"),
        description: String(localized: "Sequence number when processing multiple images. Starts at 1 for each batch."),
        example: "1, 2, 3, …"
    ),
    VariableDefinition(
        variable: "{seq:3}",
        category: String(localized: "Shortcuts", comment: "Template variable category"),
        description: String(localized: "Zero-padded sequence number. The number after the colon sets the minimum width."),
        example: "001, 002, 003, …"
    ),

    // Sports: from the folder's match setup (Faces › Match Setup)
    VariableDefinition(
        variable: "(number)",
        category: String(localized: "Sports", comment: "Template variable category"),
        description: String(localized: "Confirmed jersey or bib number for the current photo. Multiple trusted numbers are comma-separated. {number} is accepted as an alias."),
        example: "9"
    ),
    VariableDefinition(
        variable: "{match}",
        category: String(localized: "Sports", comment: "Template variable category"),
        description: String(localized: "The match set up for this folder: Team 1 – Team 2, or the one team or start list that is set. Empty without a match setup."),
        example: "Norge – Montenegro"
    ),
    VariableDefinition(
        variable: "{team1}",
        category: String(localized: "Sports", comment: "Template variable category"),
        description: String(localized: "Name of Team 1 (the home team) in this folder's match setup, or the start list in an individual event."),
        example: "Norge"
    ),
    VariableDefinition(
        variable: "{team2}",
        category: String(localized: "Sports", comment: "Template variable category"),
        description: String(localized: "Name of Team 2 (the away team) in this folder's match setup. Empty in an individual event."),
        example: "Montenegro"
    ),
    VariableDefinition(
        variable: "{teamCategory}",
        category: String(localized: "Sports", comment: "Template variable category"),
        description: String(localized: "The teams' category (women, men or mixed) in English. Set it on the team in Settings › Teams. Empty when unspecified."),
        example: "women"
    ),
    VariableDefinition(
        variable: "{teamCategory:nb}",
        category: String(localized: "Sports", comment: "Template variable category"),
        description: String(localized: "The teams' category in the language after the colon, for the language you deliver in: en, nb, nn, sv, da, de, fr, es or zh. Other codes fall back to English."),
        example: "kvinner"
    ),

    // Event: from the folder's guest list (Faces › Set Up Guest List, or the mission's event)
    VariableDefinition(
        variable: "{event}",
        category: String(localized: "Event", comment: "Template variable category: variables from the folder's guest list"),
        description: String(localized: "Name of the event whose guest list is set up for this folder. Empty without a guest list."),
        example: "Amanda 2027"
    ),
    VariableDefinition(
        variable: "{eventVenue}",
        category: String(localized: "Event", comment: "Template variable category: variables from the folder's guest list"),
        description: String(localized: "The event's venue, followed by the city when both are set."),
        example: "Haugesund Theatre, Haugesund"
    ),
    VariableDefinition(
        variable: "{guestRole}",
        category: String(localized: "Event", comment: "Template variable category: variables from the folder's guest list"),
        description: String(localized: "Role of the guests named in this photo's Person Shown, as written in the guest list. Several are comma-separated."),
        example: "Nominee"
    ),
    VariableDefinition(
        variable: "{guestAffiliation}",
        category: String(localized: "Event", comment: "Template variable category: variables from the folder's guest list"),
        description: String(localized: "Affiliation (film, company, party) of the guests named in this photo's Person Shown. Several are comma-separated."),
        example: "Film X"
    ),

    // Field references
    VariableDefinition(
        variable: "{field:title}",
        category: String(localized: "Field Reference", comment: "Template variable category"),
        description: String(localized: "Value of the Headline field from the current metadata."),
        example: ""
    ),
    VariableDefinition(
        variable: "{field:description}",
        category: String(localized: "Field Reference", comment: "Template variable category"),
        description: String(localized: "Value of the Description field."),
        example: ""
    ),
    VariableDefinition(
        variable: "{field:extendedDescription}",
        category: String(localized: "Field Reference", comment: "Template variable category"),
        description: String(localized: "Value of the Extended Description field."),
        example: ""
    ),
    VariableDefinition(
        variable: "{field:keywords}",
        category: String(localized: "Field Reference", comment: "Template variable category"),
        description: String(localized: "Comma-separated keywords."),
        example: ""
    ),
    VariableDefinition(
        variable: "{field:personShown}",
        category: String(localized: "Field Reference", comment: "Template variable category"),
        description: String(localized: "Comma-separated Person Shown names (same as {persons})."),
        example: ""
    ),
    VariableDefinition(
        variable: "{field:creator}",
        category: String(localized: "Field Reference", comment: "Template variable category"),
        description: String(localized: "Value of the Creator field."),
        example: ""
    ),
    VariableDefinition(
        variable: "{field:creatorJobTitle}",
        category: String(localized: "Field Reference", comment: "Template variable category"),
        description: String(localized: "Value of the Creator's Job Title field."),
        example: ""
    ),
    VariableDefinition(
        variable: "{field:descriptionWriter}",
        category: String(localized: "Field Reference", comment: "Template variable category"),
        description: String(localized: "Value of the Description Writer field."),
        example: ""
    ),
    VariableDefinition(
        variable: "{field:credit}",
        category: String(localized: "Field Reference", comment: "Template variable category"),
        description: String(localized: "Value of the Credit field."),
        example: ""
    ),
    VariableDefinition(
        variable: "{field:copyright}",
        category: String(localized: "Field Reference", comment: "Template variable category"),
        description: String(localized: "Value of the Copyright field."),
        example: ""
    ),
    VariableDefinition(
        variable: "{field:rightsUsageTerms}",
        category: String(localized: "Field Reference", comment: "Template variable category"),
        description: String(localized: "Value of the Rights Usage Terms field."),
        example: ""
    ),
    VariableDefinition(
        variable: "{field:webStatementOfRights}",
        category: String(localized: "Field Reference", comment: "Template variable category"),
        description: String(localized: "URL from the Web Statement of Rights field."),
        example: ""
    ),
    VariableDefinition(
        variable: "{field:digitalImageGUID}",
        category: String(localized: "Field Reference", comment: "Template variable category"),
        description: String(localized: "Persistent value from the Digital Image GUID field."),
        example: ""
    ),
    VariableDefinition(
        variable: "{field:imageSupplierImageID}",
        category: String(localized: "Field Reference", comment: "Template variable category"),
        description: String(localized: "Value from the Image Supplier Image ID field."),
        example: ""
    ),
    VariableDefinition(
        variable: "{field:jobId}",
        category: String(localized: "Field Reference", comment: "Template variable category"),
        description: String(localized: "Value of the Job ID field."),
        example: ""
    ),
    VariableDefinition(
        variable: "{field:dateCreated}",
        category: String(localized: "Field Reference", comment: "Template variable category"),
        description: String(localized: "Value of the Date Created field."),
        example: ""
    ),
    VariableDefinition(
        variable: "{field:city}",
        category: String(localized: "Field Reference", comment: "Template variable category"),
        description: String(localized: "Value of the City field."),
        example: ""
    ),
    VariableDefinition(
        variable: "{field:sublocation}",
        category: String(localized: "Field Reference", comment: "Template variable category"),
        description: String(localized: "Value of the Sublocation field."),
        example: ""
    ),
    VariableDefinition(
        variable: "{field:provinceState}",
        category: String(localized: "Field Reference", comment: "Template variable category"),
        description: String(localized: "Value of the State / Province field."),
        example: ""
    ),
    VariableDefinition(
        variable: "{field:country}",
        category: String(localized: "Field Reference", comment: "Template variable category"),
        description: String(localized: "Value of the Country field."),
        example: ""
    ),
    VariableDefinition(
        variable: "{field:countryCode}",
        category: String(localized: "Field Reference", comment: "Template variable category"),
        description: String(localized: "3-letter ISO country code from the Country Code field."),
        example: "NOR"
    ),
    VariableDefinition(
        variable: "{field:gps}",
        category: String(localized: "Field Reference", comment: "Template variable category"),
        description: String(localized: "GPS latitude and longitude in decimal degrees (same as {gps})."),
        example: "59.913900, 10.752200"
    ),
    VariableDefinition(
        variable: "{field:latitude}",
        category: String(localized: "Field Reference", comment: "Template variable category"),
        description: String(localized: "GPS latitude in decimal degrees (same as {latitude})."),
        example: "59.913900"
    ),
    VariableDefinition(
        variable: "{field:longitude}",
        category: String(localized: "Field Reference", comment: "Template variable category"),
        description: String(localized: "GPS longitude in decimal degrees (same as {longitude})."),
        example: "10.752200"
    ),
    VariableDefinition(
        variable: "{field:event}",
        category: String(localized: "Field Reference", comment: "Template variable category"),
        description: String(localized: "Value of the Event field."),
        example: ""
    ),
    VariableDefinition(
        variable: "{field:instructions}",
        category: String(localized: "Field Reference", comment: "Template variable category"),
        description: String(localized: "Value of the Instructions field."),
        example: ""
    ),
    VariableDefinition(
        variable: "{field:source}",
        category: String(localized: "Field Reference", comment: "Template variable category"),
        description: String(localized: "Value of the Source field."),
        example: ""
    ),
    VariableDefinition(
        variable: "{field:digitalSourceType}",
        category: String(localized: "Field Reference", comment: "Template variable category"),
        description: String(localized: "Display name of the Digital Source Type."),
        example: ""
    ),
    VariableDefinition(
        variable: "{field:urgency}",
        category: String(localized: "Field Reference", comment: "Template variable category"),
        description: String(localized: "Numeric editorial urgency from 1 (most urgent) through 8 (least urgent)."),
        example: "2"
    ),
    ]

    static var grouped: [(category: String, items: [VariableDefinition])] {
        let byCategory = Dictionary(grouping: all, by: \.category)
        return categoryOrder.compactMap { category in
            guard let items = byCategory[category], !items.isEmpty else { return nil }
            return (category, items)
        }
    }
}

struct VariableReferenceView: View {
    @Binding var isPresented: Bool
    var onInsert: ((String) -> Void)?

    @State private var searchText = ""
    @State private var selectedIndex = 0
    @FocusState private var searchFocused: Bool

    private var filteredVariables: [VariableDefinition] {
        guard !searchText.isEmpty else { return VariableCatalog.all }
        let query = searchText.lowercased()
        return VariableCatalog.all.filter {
            $0.variable.lowercased().contains(query) ||
            $0.description.lowercased().contains(query) ||
            $0.category.lowercased().contains(query) ||
            $0.example.lowercased().contains(query)
        }
    }

    private var groupedVariables: [(category: String, items: [VariableDefinition])] {
        let grouped = Dictionary(grouping: filteredVariables, by: \.category)
        return VariableCatalog.categoryOrder.compactMap { cat in
            guard let items = grouped[cat], !items.isEmpty else { return nil }
            return (category: cat, items: items)
        }
    }

    private var orderedVariables: [VariableDefinition] {
        groupedVariables.flatMap(\.items)
    }

    private var selectedVariable: VariableDefinition? {
        guard !orderedVariables.isEmpty else { return nil }
        let clampedIndex = min(max(selectedIndex, 0), orderedVariables.count - 1)
        return orderedVariables[clampedIndex]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header
            Divider()
            searchBar
            Divider()
            variableList
        }
        .frame(width: 480, height: 420)
        .focusable()
        .onAppear {
            searchFocused = true
            selectedIndex = 0
        }
        .onChange(of: searchText) { _, _ in
            selectedIndex = 0
        }
        .onKeyPress(.upArrow) {
            moveSelection(-1)
            return .handled
        }
        .onKeyPress(.downArrow) {
            moveSelection(1)
            return .handled
        }
        .onKeyPress(.return) {
            insertSelectedVariable()
            return .handled
        }
        .onKeyPress(.escape) {
            isPresented = false
            return .handled
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack {
            Label("Variable Reference", systemImage: "curlybraces")
                .font(.headline)
            Spacer()
            Button {
                isPresented = false
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close")
            .help("Close")
        }
        .padding(.horizontal)
        .padding(.vertical, 10)
    }

    // MARK: - Search

    private var searchBar: some View {
        HStack {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            TextField("Filter variables\u{2026}", text: $searchText)
                .textFieldStyle(.plain)
                .focused($searchFocused)
                .onKeyPress(.upArrow) {
                    moveSelection(-1)
                    return .handled
                }
                .onKeyPress(.downArrow) {
                    moveSelection(1)
                    return .handled
                }
                .onKeyPress(.return) {
                    insertSelectedVariable()
                    return .handled
                }
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear search")
            }
        }
        .padding(.horizontal)
        .padding(.vertical, 8)
    }

    // MARK: - List

    private var variableList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if groupedVariables.isEmpty {
                        Text("No matching variables")
                            .foregroundStyle(.secondary)
                            .padding()
                    } else {
                        ForEach(groupedVariables, id: \.category) { group in
                            sectionHeader(group.category)
                            ForEach(group.items) { item in
                                variableRow(item, isSelected: item.id == selectedVariable?.id)
                                    .id(item.id)
                                Divider().padding(.leading, 12)
                            }
                        }
                    }
                }
            }
            .onChange(of: selectedIndex) { _, _ in
                if let selected = selectedVariable {
                    proxy.scrollTo(selected.id, anchor: .center)
                }
            }
        }
    }

    private func sectionHeader(_ title: String) -> some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .padding(.top, 10)
            .padding(.bottom, 4)
    }

    private func variableRow(_ item: VariableDefinition, isSelected: Bool) -> some View {
        Button {
            select(item)
            onInsert?(item.variable)
        } label: {
            HStack(alignment: .top, spacing: 8) {
                Text(item.variable)
                    .font(.system(.body, design: .monospaced))
                    .foregroundStyle(.primary)
                    .frame(minWidth: 160, alignment: .leading)

                VStack(alignment: .leading, spacing: 2) {
                    Text(item.description)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.leading)
                    if !item.example.isEmpty {
                        Text("e.g. \(item.example)")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }

                Spacer()

                if isSelected {
                    Image(systemName: "return")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background {
            RoundedRectangle(cornerRadius: 4)
                .fill(isSelected ? Color.accentColor.opacity(0.18) : .primary.opacity(0.001))
        }
        .modifier(PointingHandHoverCursor())
    }

    private struct PointingHandHoverCursor: ViewModifier {
        @State private var cursorPushed = false

        func body(content: Content) -> some View {
            content
                .onHover { hovering in
                    if hovering && !cursorPushed {
                        NSCursor.pointingHand.push()
                        cursorPushed = true
                    } else if !hovering && cursorPushed {
                        NSCursor.pop()
                        cursorPushed = false
                    }
                }
                .onDisappear {
                    if cursorPushed {
                        NSCursor.pop()
                        cursorPushed = false
                    }
                }
        }
    }

    private func select(_ item: VariableDefinition) {
        if let index = orderedVariables.firstIndex(where: { $0.id == item.id }) {
            selectedIndex = index
        }
    }

    private func moveSelection(_ delta: Int) {
        guard !orderedVariables.isEmpty else { return }
        let next = min(max(selectedIndex + delta, 0), orderedVariables.count - 1)
        selectedIndex = next
    }

    private func insertSelectedVariable() {
        guard let selected = selectedVariable else { return }
        onInsert?(selected.variable)
    }
}
