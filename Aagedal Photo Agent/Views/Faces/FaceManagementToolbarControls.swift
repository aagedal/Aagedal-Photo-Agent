import SwiftUI

/// Sort order for the face groups. Lives in the main window toolbar while face management is
/// open, so the expanded view's own toolbar row stays uncrowded.
struct FaceGroupSortMenu: View {
    @Bindable var viewModel: FaceRecognitionViewModel

    var body: some View {
        Menu {
            ForEach(FaceGroupSortMode.allCases, id: \.self) { mode in
                Button {
                    viewModel.sortMode = mode
                } label: {
                    HStack {
                        Text(mode.expandedMenuTitle)
                        if viewModel.sortMode == mode {
                            Spacer()
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        } label: {
            Label("Sort Groups", systemImage: "arrow.up.arrow.down")
        }
        .help("Sort groups (\(viewModel.sortMode.expandedMenuTitle))")
        .accessibilityLabel("Sort groups")
    }
}

/// Live sharpness filter: hides too-blurry faces from the groups without re-scanning.
struct FaceSharpnessToolbarControl: View {
    @Bindable var viewModel: FaceRecognitionViewModel

    private var valueText: String {
        viewModel.displayQualityThreshold <= 0
            ? String(localized: "Off", comment: "Sharpness filter is disabled")
            : String(format: "%.2f", viewModel.displayQualityThreshold)
    }

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "camera.filters")
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Slider(value: $viewModel.displayQualityThreshold,
                   in: 0...FaceRecognitionDefaults.minFaceQualityMax, step: 0.01)
                .controlSize(.small)
                .frame(width: 110)
                .accessibilityLabel("Sharpness filter")
                .accessibilityValue(valueText)
            Text(valueText)
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(width: 30, alignment: .trailing)
        }
        .padding(.horizontal, 4)
        .help("Sharpness filter: hide blurry faces from the groups without rescanning")
    }
}

extension FaceGroupSortMode {
    /// Localized menu title; `rawValue` stays English.
    var expandedMenuTitle: String {
        switch self {
        case .manual: String(localized: "Insertion Order", comment: "Face group sort order")
        case .bySize: String(localized: "Largest First", comment: "Face group sort order")
        }
    }
}
