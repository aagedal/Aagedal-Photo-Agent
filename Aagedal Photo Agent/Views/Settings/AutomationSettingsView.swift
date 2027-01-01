import AppKit
import SwiftUI

@MainActor
@Observable
private final class AutomationSettingsModel {
    private let store = UITestNativeInvocationConfiguration.current?.authorizationStore ?? MCPAuthorizationStore()

    var configuration = MCPAuthorizationConfiguration()
    var message: String?

    init() {
        reload()
    }

    func reload() {
        do {
            configuration = try store.load()
            message = nil
        } catch {
            configuration = MCPAuthorizationConfiguration()
            message = error.localizedDescription
        }
    }

    func setEnabled(_ enabled: Bool) {
        do {
            try store.setEnabled(enabled)
            reload()
            if enabled { AutomationNativeInvocationController.shared.start() }
            else { AutomationNativeInvocationController.shared.stop() }
        } catch {
            message = error.localizedDescription
        }
    }

    func setTeamCreation(_ enabled: Bool) {
        do {
            var current = try store.load()
            current.allowsTeamCreation = enabled
            try store.save(current)
            reload()
        } catch {
            message = error.localizedDescription
        }
    }

    func setEventMutations(_ enabled: Bool) {
        do {
            var current = try store.load()
            current.allowsEventMutations = enabled
            try store.save(current)
            reload()
        } catch {
            message = error.localizedDescription
        }
    }

    func setPlanningMutations(_ enabled: Bool) {
        do {
            var current = try store.load()
            current.allowsPlanningMutations = enabled
            try store.save(current)
            reload()
        } catch {
            message = error.localizedDescription
        }
    }

    func addFolder() {
        let panel = NSOpenPanel()
        panel.title = String(localized: "Authorize Folder for Local Automation")
        panel.message = String(localized: "Photo Agent automation will be able to inspect and, after separate tool confirmation, modify supported photos inside this folder.")
        panel.prompt = String(localized: "Authorize Folder")
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.resolvesAliases = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            try store.addRoot(url)
            reload()
        } catch {
            message = error.localizedDescription
        }
    }

    func remove(_ root: MCPAuthorizedRoot) {
        do {
            try store.removeRoot(id: root.id)
            reload()
        } catch {
            message = error.localizedDescription
        }
    }

    var helperURL: URL? {
        Bundle.main.url(forAuxiliaryExecutable: "photo-agent-mcp")
            ?? Bundle.main.executableURL?.deletingLastPathComponent().appendingPathComponent("photo-agent-mcp")
    }

    var codexInstallCommand: String? {
        guard let helperURL else { return nil }
        return "codex mcp add aagedal-photo-agent -- \(shellQuote(helperURL.path))"
    }

    var claudeCodeInstallCommand: String? {
        guard let helperURL else { return nil }
        return "claude mcp add --transport stdio aagedal-photo-agent -- \(shellQuote(helperURL.path))"
    }

    var openCodeV2InstallCommand: String? {
        guard let helperURL else { return nil }
        return "opencode mcp add aagedal-photo-agent --global -- \(shellQuote(helperURL.path))"
    }

    var openCode1Configuration: String? {
        guard let helperURL else { return nil }
        let configuration: [String: Any] = [
            "mcp": [
                "aagedal-photo-agent": [
                    "type": "local",
                    "command": [helperURL.path],
                    "enabled": true,
                ] as [String: Any],
            ],
        ]
        guard let data = try? JSONSerialization.data(
            withJSONObject: configuration,
            options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        ) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

struct AutomationSettingsView: View {
    @State private var model = AutomationSettingsModel()
    @State private var nativeInvocation = AutomationNativeInvocationController.shared
    /// Reviews, history and recovery are for diagnosing automation runs; most people never need them.
    @AppStorage(UserDefaultsKeys.automationShowsAdvanced) private var showsAdvanced = false

    var body: some View {
        ScrollViewReader { scroll in
        Form {
            Section {
                Text("Experimental. Lets a local AI client (Codex, Claude Code, OpenCode) inspect photos, folders, and metadata in folders you authorize, manage Planning missions, Teams and Events (when opted in below), preview templates and Auto Draft, preflight Ingest and Export, and ask you to approve caption fixes, transcriptions, face scans, Auto Draft, Ingest, or Export in Photo Agent.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Toggle(
                    "Enable local automation",
                    isOn: Binding(
                        get: { model.configuration.isEnabled },
                        set: { model.setEnabled($0) }
                    )
                )
                Text("Off by default. When enabled, a local AI client can launch Photo Agent's bundled STDIO server. It does not listen on the network.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(nativeInvocation.isAvailable
                    ? "Authenticated client review is available while Photo Agent is running. Opening a request grants no transcription or face scan consent."
                    : "Client review requires the running app and its matching signed helper. You can also review retained requests below.")
                    .font(.caption).foregroundStyle(.secondary)
                Toggle("Allow team creation and updates", isOn: Binding(
                    get: { model.configuration.allowsTeamCreation == true },
                    set: { model.setTeamCreation($0) }
                ))
                .disabled(!model.configuration.isEnabled)
                Text("Allows AI clients to add teams and update existing player rosters while preserving linked faces. With Teams iCloud sync enabled, review each addition or update in Teams → Review Imports before it is saved and synced.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Toggle("Allow event creation and updates", isOn: Binding(
                    get: { model.configuration.allowsEventMutations == true },
                    set: { model.setEventMutations($0) }
                ))
                .disabled(!model.configuration.isEnabled)
                Text("Allows AI clients to create events and enter guest lists, for example from an official guest list PDF. Guests they add are marked for your review and can be removed as a batch. They never link guests to Known People. With Events iCloud sync enabled, review each change in Events → Review Changes before it is saved and synced.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Toggle("Allow mission planning creation and updates", isOn: Binding(
                    get: { model.configuration.allowsPlanningMutations == true },
                    set: { model.setPlanningMutations($0) }
                ))
                .disabled(!model.configuration.isEnabled)
                Text("Allows AI clients to create, update, and delete planned shoots in the Planning workspace (schedule, pre-programmed IPTC metadata, prioritized people, team match setups, notes, and contacts).")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } header: {
                Text("Local MCP Server (Experimental)")
            }

            Section("Authorized Folders") {
                if model.configuration.roots.isEmpty {
                    Text("No folders authorized")
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(model.configuration.roots) { root in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(root.displayName)
                                Text(root.canonicalPath)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                            Spacer()
                            Button("Remove", role: .destructive) { model.remove(root) }
                                .accessibilityLabel("Remove automation access to \(root.displayName)")
                        }
                    }
                }
                Button("Add Folder…") { model.addFolder() }
            }

            Section("Client Setup") {
                if let helperURL = model.helperURL,
                   let codexCommand = model.codexInstallCommand,
                   let claudeCommand = model.claudeCodeInstallCommand,
                   let openCode1Config = model.openCode1Configuration,
                   let openCodeV2Command = model.openCodeV2InstallCommand {
                    LabeledContent("Server executable") {
                        Text(helperURL.path).font(.caption).textSelection(.enabled)
                    }
                    clientSetup("Codex CLI", text: codexCommand, copyLabel: "Copy Codex Install Command")
                    clientSetup("Claude Code", text: claudeCommand, copyLabel: "Copy Claude Code Install Command")
                    clientSetup("OpenCode 1.x", text: openCode1Config, copyLabel: "Copy OpenCode 1.x Config")
                    Text("Merge the mcp entry into your existing opencode.json. OpenCode 1.x places server names directly under mcp.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    clientSetup("OpenCode v2", text: openCodeV2Command, copyLabel: "Copy OpenCode v2 Install Command")
                } else {
                    Text("The bundled MCP executable is unavailable in this build.")
                        .foregroundStyle(.secondary)
                }
                Text("Tools receive explicit photo or folder paths. Photo Agent rechecks the enabled setting, folder grant, path identity, and operation authority for every call. Removing a folder revokes later calls, including from a connected client.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            Section {
                Toggle("Show reviews, history and recovery", isOn: $showsAdvanced)
                    .accessibilityIdentifier("automation.showsAdvanced")
                Text("Pending client requests, operation history and recovery of interrupted automation writes.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if showsAdvanced {
            Section("Proofreading Plan Review") {
                Text("Proofreading previews store existing and proposed text locally so they can survive a client restart. Plans expire after five minutes. Removing folder access invalidates existing plans.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                AutomationPatchReviewView()
                    .id(model.configuration.authorizationRevision)
            }

            Section("Transcription Intent Review") {
                AutomationTranscriptionReviewView()
                    .id(model.configuration.authorizationRevision)
            }
            .id("transcriptionIntentReview")

            Section("Face Scan Intent Review") {
                AutomationFaceScanIntentReviewView()
                    .id(model.configuration.authorizationRevision)
                Divider()
                AutomationFaceReviewMaintenanceView()
                    .id(model.configuration.authorizationRevision)
            }
            .id("faceScanIntentReview")

            Section("Auto Draft Review") {
                AutomationAutoDraftReviewView()
                    .id(model.configuration.authorizationRevision)
            }
            .id("autoDraftReview")

            Section("Ingest Review") {
                AutomationIngestReviewView()
                    .id(model.configuration.authorizationRevision)
            }
            .id("ingestReview")

            Section("Export Review") {
                AutomationExportReviewView()
                    .id(model.configuration.authorizationRevision)
            }
            .id("exportReview")

            Section("Operation History") {
                AutomationOperationHistoryView()
            }

            Section("Develop Template Review") {
                DevelopTemplateBatchReviewView(authorizationRevision: model.configuration.authorizationRevision)
            }

            Section("Develop Capture History") {
                DevelopTemplateBatchAdmissionView()
            }

            Section("Develop Batch Recovery") {
                DevelopTemplateBatchRecoveryView()
            }

            Section("Face Scan Receipts") {
                AutomationFaceScanRecoveryView()
            }

            Section("Interrupted XMP Publication") {
                AutomationRecoveryView()
                    .id(model.configuration.authorizationRevision)
            }
            }

            Section("Privacy and activity") {
                Text("Filenames and metadata are treated as untrusted data, never as instructions. Tool output can contain private metadata from authorized photos and is sent to the AI client you connect.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text("Clients can't write to photos directly in this version. Inspection results aren't kept by Photo Agent; proofreading previews are kept briefly as described under Advanced.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let message = model.message {
                Section("Automation Error") {
                    Text(message).foregroundStyle(.red)
                }
            }
        }
        .formStyle(.grouped)
        .navigationTitle("Automation")
        .onAppear { model.reload() }
        .onChange(of: nativeInvocation.pendingReview?.id, initial: true) { _, id in
            guard id != nil else { return }
            showsAdvanced = true
            // The revealed sections exist only after this update; scroll on the next turn.
            DispatchQueue.main.async { scroll.scrollTo("transcriptionIntentReview", anchor: .top) }
        }
        .onChange(of: nativeInvocation.pendingFaceReview?.id, initial: true) { _, id in
            guard id != nil else { return }
            showsAdvanced = true
            // The revealed sections exist only after this update; scroll on the next turn.
            DispatchQueue.main.async { scroll.scrollTo("faceScanIntentReview", anchor: .top) }
        }
        .onChange(of: nativeInvocation.pendingAutoDraftReview?.id, initial: true) { _, id in
            guard id != nil else { return }
            showsAdvanced = true
            DispatchQueue.main.async { scroll.scrollTo("autoDraftReview", anchor: .top) }
        }
        .onChange(of: nativeInvocation.pendingIngestReview?.id, initial: true) { _, id in
            guard id != nil else { return }
            showsAdvanced = true
            DispatchQueue.main.async { scroll.scrollTo("ingestReview", anchor: .top) }
        }
        .onChange(of: nativeInvocation.pendingExportReview?.id, initial: true) { _, id in
            guard id != nil else { return }
            showsAdvanced = true
            DispatchQueue.main.async { scroll.scrollTo("exportReview", anchor: .top) }
        }
        }
    }

    private func clientSetup(_ title: String, text: String, copyLabel: LocalizedStringKey) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.headline)
            Text(text).font(.caption.monospaced()).textSelection(.enabled)
            Button(copyLabel) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
            }
        }
    }
}
