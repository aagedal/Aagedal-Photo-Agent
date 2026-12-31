import Foundation

/// Text-only GGUF downloads pinned to an immutable revision, size and SHA-256.
nonisolated enum DescriptionAssistantDownloadModel: String, CaseIterable, Identifiable, Sendable {
    case gemma4_12B = "gemma-4-12b-it-q4-k-m"
    case gemma4_E4B = "gemma-4-e4b-it-q4-k-m"
    case qwen35_9B = "qwen-3-5-9b-q4-k-m"
    case inkling2Mini = "inkling-2-mini-ud-q4-k-m"
    case museGlimmer15_30B = "muse-glimmer-1-5-30b-ud-q4-k-xl"
    static let recommended: Self = .gemma4_12B
    static let maximumDownloadByteCount: Int64 = 20_000_000_000
    var id: String { rawValue }

    var title: String {
        switch self {
        case .gemma4_12B: String(localized: "Gemma 4 12B — Recommended")
        case .gemma4_E4B: String(localized: "Gemma 4 E4B — Lightweight")
        case .qwen35_9B: "Qwen3.5 9B"
        case .inkling2Mini: String(localized: "Inkling-2-Mini — Fast MoE")
        case .museGlimmer15_30B: String(localized: "Muse Glimmer 1.5 30B — High quality")
        }
    }
    var purpose: String {
        switch self {
        case .gemma4_12B: String(localized: "Recommended balance of multilingual writing quality and memory use.")
        case .gemma4_E4B: String(localized: "Lighter Gemma 4 option for Macs with less memory. Writing quality may be lower than 12B.")
        case .qwen35_9B: String(localized: "A smaller multilingual alternative for grammar and wording assistance.")
        case .inkling2Mini: String(localized: "Fast 26.4B mixture-of-experts model (3.4B active parameters per token). Needs 32 GB RAM to hold all weights.")
        case .museGlimmer15_30B: String(localized: "High-quality 30B dense model for polished writing and reasoning. Needs substantially more RAM.")
        }
    }

    /// Guidance for total Mac memory, including macOS, the app and inference overhead.
    /// These are recommendations, not measured minimums or admission limits.
    var recommendedMemoryGB: Int {
        switch self {
        case .gemma4_E4B, .qwen35_9B: 16
        case .gemma4_12B: 24
        case .inkling2Mini, .museGlimmer15_30B: 32
        }
    }
    var memoryGuidance: String {
        String(localized: "Recommended Mac RAM: \(recommendedMemoryGB) GB or more. Download size is not total memory use.")
    }
    func hasMemoryWarning(physicalMemory: UInt64 = ProcessInfo.processInfo.physicalMemory) -> Bool {
        physicalMemory < UInt64(recommendedMemoryGB) * 1_073_741_824
    }
    var downloadSize: String {
        ByteCountFormatter.string(fromByteCount: artifact.byteCount, countStyle: .decimal)
    }

    private var pin: (repo: String, revision: String, file: String, bytes: Int64, sha256: String) {
        switch self {
        case .gemma4_12B:
            ("unsloth/gemma-4-12B-it-GGUF", "fc034cfff751157913579611efad8462ac1be606",
             "gemma-4-12b-it-Q4_K_M.gguf", 7_121_861_440,
             "0a270ec9fe6b34f4a0d33992b6135117b484ebc4766ab76b51d4ae8c457e4c42")
        case .gemma4_E4B:
            ("unsloth/gemma-4-E4B-it-GGUF", "bfc15c382204943c3a8fff0c750b94ae2364d7a3",
             "gemma-4-E4B-it-Q4_K_M.gguf", 4_977_171_584,
             "85a896a047553e842f25297ee5b031d64ff30147d9c4af17b1e4b394cd1fab87")
        case .qwen35_9B:
            ("unsloth/Qwen3.5-9B-GGUF", "3885219b6810b007914f3a7950a8d1b469d598a5",
             "Qwen3.5-9B-Q4_K_M.gguf", 5_680_522_464,
             "03b74727a860a56338e042c4420bb3f04b2fec5734175f4cb9fa853daf52b7e8")
        case .inkling2Mini:
            ("unsloth/Inkling-2-Mini-GGUF", "8078d149286eec7193795413b9e0643da6d11fa1",
             "Inkling-2-Mini-UD-Q4_K_M.gguf", 16_610_544_608,
             "78fcedcf93c5d1bfe83e225513b71392bb52259be0eaa5f8899c856a2e5834ae")
        case .museGlimmer15_30B:
            ("unsloth/Muse-Glimmer-1.5-30B-GGUF", "3fd47b689ebdc2e160b537717cae869a85e1811a",
             "Muse-Glimmer-1.5-30B-UD-Q4_K_XL.gguf", 15_686_273_120,
             "638bff03d01a73b9a6efb869f8044e629f42664e947d1fc41956cdc192d584fa")
        }
    }
    var sourceURL: URL { URL(string: "https://huggingface.co/\(pin.repo)")! }
    var artifact: WhisperDownloadableModel {
        WhisperDownloadableModel(id: rawValue, title: title, byteCount: pin.bytes, sha256: pin.sha256,
            url: sourceURL.appendingPathComponent("resolve/\(pin.revision)/\(pin.file)"), fileName: pin.file)
    }
    static var storageDirectory: URL {
        AppPaths.applicationSupportDirectoryURL
            .appendingPathComponent("DescriptionModels", isDirectory: true)
    }
    var installedFile: URL { Self.storageDirectory.appendingPathComponent(pin.file) }
}
