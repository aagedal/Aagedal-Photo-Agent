import SwiftUI

nonisolated struct TechnicalMetadataDisplayRow: Equatable, Sendable {
    let label: String
    let value: String
}

struct TechnicalMetadataView: View {
    let metadata: TechnicalMetadata?
    let fileSize: Int64
    /// Current EXIF orientation of the selected image, used to display oriented
    /// (rather than stored) resolution. Defaults to 1 (no swap).
    var orientation: Int = 1
    var croppedResolution: String?

    @AppStorage(UserDefaultsKeys.technicalMetadataExpanded) private var isExpanded = true

    static func displayRows(
        metadata: TechnicalMetadata?,
        fileSize: Int64,
        orientation: Int = 1,
        croppedResolution: String? = nil,
        isExpanded: Bool
    ) -> [TechnicalMetadataDisplayRow] {
        var rows: [TechnicalMetadataDisplayRow] = []

        if let m = metadata {
            if isExpanded {
                if let camera = m.camera {
                    rows.append(.init(label: String(localized: "Camera"), value: camera))
                }
                if let sn = m.serialNumber {
                    rows.append(.init(label: String(localized: "Serial No."), value: sn))
                }
                if let sw = m.software {
                    rows.append(.init(label: String(localized: "Firmware"), value: sw))
                }
                if let lens = m.lens {
                    rows.append(.init(label: String(localized: "Lens"), value: lens))
                }
                if let lid = m.lensID {
                    rows.append(.init(label: String(localized: "Lens ID"), value: lid))
                }
                if let date = m.captureDate {
                    rows.append(.init(label: String(localized: "Captured"), value: date))
                }
                if let modified = m.modifiedDate {
                    rows.append(.init(label: String(localized: "Modified"), value: modified))
                }
                if let fl = m.focalLength {
                    rows.append(.init(label: String(localized: "Focal Length"), value: fl))
                }
                if let ap = m.aperture {
                    rows.append(.init(label: String(localized: "Aperture"), value: ap))
                }
                if let ss = m.shutterSpeed {
                    rows.append(.init(label: String(localized: "Shutter Speed"), value: ss))
                }
                if let iso = m.iso {
                    rows.append(.init(label: "ISO", value: iso))
                }
                if let wb = m.whiteBalance {
                    rows.append(.init(label: String(localized: "White Balance"), value: wb))
                }
                if let sc = m.shutterCount {
                    rows.append(.init(label: String(localized: "Shutter Count"), value: sc.formatted()))
                }
                if let ct = m.cameraTemperature {
                    rows.append(.init(label: String(localized: "Camera Temp."), value: String(localized: "\(ct) °C")))
                }
            }

            if let res = m.resolution(orientation: orientation) {
                rows.append(.init(label: String(localized: "Resolution"), value: res))
            }
            if let cropped = croppedResolution {
                rows.append(.init(label: String(localized: "Cropped"), value: cropped))
            }
            if let bd = m.bitDepth {
                rows.append(.init(label: String(localized: "Bit Depth"), value: String(localized: "\(bd)-bit")))
            }
            if let cs = m.colorSpace {
                rows.append(.init(label: String(localized: "Color Space"), value: cs))
            }
        }

        if isExpanded || rows.isEmpty {
            rows.append(.init(
                label: String(localized: "File Size"),
                value: ByteCountFormatter.string(fromByteCount: fileSize, countStyle: .file)
            ))
        }

        return rows
    }

    private var displayedRows: [TechnicalMetadataDisplayRow] {
        Self.displayRows(
            metadata: metadata,
            fileSize: fileSize,
            orientation: orientation,
            croppedResolution: croppedResolution,
            isExpanded: isExpanded
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) {
                    isExpanded.toggle()
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .frame(width: 10)
                    Text("Technical Metadata")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(isExpanded ? .primary : .secondary)
                    Spacer(minLength: 4)
                    if !isExpanded {
                        Text("Essentials")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(isExpanded ? String(localized: "Collapse to essentials") : String(localized: "Show all technical metadata"))
            .accessibilityLabel("Technical Metadata")
            .accessibilityValue(isExpanded ? String(localized: "Expanded") : String(localized: "Collapsed to essentials"))
            .accessibilityHint(
                isExpanded
                    ? String(localized: "Collapse to resolution, bit depth, and color space")
                    : String(localized: "Expand all technical metadata fields")
            )

            VStack(alignment: .leading, spacing: 2) {
                ForEach(displayedRows, id: \.label) { item in
                    row(item.label, item.value)
                }
            }
            .font(.caption)
        }
    }

    private func row(_ label: String, _ value: String) -> some View {
        CopyableMetadataRow(label: label, value: value)
    }
}

/// A label/value row that copies its value to the clipboard when clicked.
private struct CopyableMetadataRow: View {
    let label: String
    let value: String

    @State private var isHovering = false
    @State private var showsCopied = false
    @State private var resetTask: Task<Void, Never>?

    var body: some View {
        Button(action: copyValue) {
            HStack {
                Text(label)
                    .foregroundStyle(.secondary)
                Spacer()
                if showsCopied {
                    Label("Copied", systemImage: "checkmark")
                        .foregroundStyle(.secondary)
                } else {
                    Text(value)
                        .lineLimit(1)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .background(
            RoundedRectangle(cornerRadius: 4)
                .fill(.primary.opacity(isHovering ? 0.07 : 0))
                .padding(.horizontal, -4)
                .padding(.vertical, -1)
        )
        .onHover { isHovering = $0 }
        .help("Copy value")
        .accessibilityLabel("\(label), \(value)")
        .accessibilityValue(showsCopied ? String(localized: "Copied") : value)
        .accessibilityHint("Copy this value to the clipboard")
    }

    private func copyValue() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
        showsCopied = true
        resetTask?.cancel()
        resetTask = Task {
            try? await Task.sleep(for: .seconds(1.2))
            guard !Task.isCancelled else { return }
            showsCopied = false
        }
    }
}
