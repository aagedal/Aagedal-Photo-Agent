import SwiftUI
import Testing
import AppKit
import Foundation
@testable import Aagedal_Photo_Agent

@Suite("Full-screen culling shortcuts")
struct FullScreenShortcutTests {
    private static let numberKeyCodes = [
        29, // 0
        18, // 1
        19, // 2
        20, // 3
        21, // 4
        23, // 5
        22, // 6
        26, // 7
        28, // 8
        25, // 9
    ]

    @Test("Bare digits map 0–5 to ratings and 6–9 to color labels")
    func bareDigitMappings() {
        for (number, keyCode) in Self.numberKeyCodes.enumerated() {
            let expected: FullScreenNumberShortcut = number <= 5
                ? .rating(number)
                : .colorLabel(number - 5)

            #expect(
                FullScreenNumberShortcut.resolve(
                    keyCode: keyCode,
                    command: false,
                    option: false
                ) == expected
            )
        }
    }

    @Test("Command digit mappings retain the menu shortcuts")
    func modifiedDigitMappings() {
        for (number, keyCode) in Self.numberKeyCodes.enumerated() {
            let rating = FullScreenNumberShortcut.resolve(
                keyCode: keyCode,
                command: true,
                option: false
            )
            #expect(rating == (number <= 5 ? .rating(number) : nil))

            let label = FullScreenNumberShortcut.resolve(
                keyCode: keyCode,
                command: true,
                option: true
            )
            #expect(label == (number <= 8 ? .colorLabel(number) : nil))
        }
    }

    @Test("Option-only digits are not intercepted")
    func optionOnlyDigitsAreIgnored() {
        for keyCode in Self.numberKeyCodes {
            #expect(
                FullScreenNumberShortcut.resolve(
                    keyCode: keyCode,
                    command: false,
                    option: true
                ) == nil
            )
        }
    }

    @Test("Hold-D (.cropOnly) preserves local mask Anonymizer redactions while muting tonal adjustments")
    func cropOnlyPreservesLocalAnonymizerRedactions() throws {
        var mask = MaskAdjustment(name: "Blurred Face", geometry: EllipseMaskGeometry())
        mask.exposure = 1.5
        mask.saturation = 30
        mask.anonymizer = AnonymizerSettings(amount: 80)

        var tonalOnlyMask = MaskAdjustment(name: "Sky", geometry: EllipseMaskGeometry())
        tonalOnlyMask.exposure = -1.0

        var settings = CameraRawSettings()
        settings.exposure2012 = 0.8
        settings.localAdjustments = [mask, tonalOnlyMask]

        let projected = try #require(
            FullScreenEditRenderMode.cropOnly.projectedSettings(from: settings, isNativeHDR: false)
        )
        #expect(projected.exposure2012 == nil)
        let keptMasks = try #require(projected.localAdjustments)
        #expect(keptMasks.count == 1)
        #expect(keptMasks[0].id == mask.id)
        #expect(keptMasks[0].anonymizer?.amount == 80)
        #expect(keptMasks[0].exposure == nil)
        #expect(keptMasks[0].saturation == nil)
    }

    @Test("Rating stars and color-label choices remain semantic buttons")
    func accessibleRatingAndLabelControls() throws {
        let workspace = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: workspace.appendingPathComponent(
                "Aagedal Photo Agent/Views/Browser/FullScreenImageView.swift"
            ),
            encoding: .utf8
        )

        let ratingOverlay = try #require(source.slice(
            from: "private func starRatingOverlay",
            through: "// MARK: - Presenter"
        ))
        #expect(ratingOverlay.contains("ForEach(1...5"))
        #expect(ratingOverlay.contains("Button {"))
        #expect(!ratingOverlay.contains(".onTapGesture"))
        #expect(ratingOverlay.contains(".accessibilityLabel(\"\\(star) star rating\")"))
        #expect(ratingOverlay.contains(".accessibilityValue("))
        #expect(ratingOverlay.contains(".accessibilityIdentifier(\"fullScreen.rating.\\(star)\")"))

        let labelOverlay = try #require(source.slice(
            from: "private func colorLabelOverlay",
            through: "private func starRatingOverlay"
        ))
        #expect(labelOverlay.contains("ForEach(ColorLabel.allCases"))
        #expect(labelOverlay.contains("Button {"))
        #expect(labelOverlay.contains(".accessibilityLabel(\"\\(label.displayName) color label\")"))
        #expect(labelOverlay.contains(".accessibilityValue("))
        #expect(labelOverlay.contains(".accessibilityIdentifier(\"fullScreen.colorLabel.\\(label.rawValue)\")"))
        #expect(labelOverlay.contains("picker expanded"))
        #expect(labelOverlay.contains("picker collapsed"))
    }

    @Test("Shared photo deletion alert auto-selects Move to Trash as default action and clears state on Cancel")
    func photoDeletionAlertDefaultActionContract() throws {
        let workspace = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: workspace.appendingPathComponent(
                "Aagedal Photo Agent/Views/Browser/FullScreenImageView.swift"
            ),
            encoding: .utf8
        )

        let modifier = try #require(source.slice(
            from: "private struct ImageDeletionConfirmationModifier",
            through: "extension View {"
        ))
        #expect(modifier.contains("Button(\"Move to Trash\")"))
        #expect(!modifier.contains("Button(\"Move to Trash\", role: .destructive)"))
        #expect(modifier.contains(".keyboardShortcut(.defaultAction)"))
        #expect(modifier.contains("Button(\"Cancel\", role: .cancel)"))
        #expect(modifier.contains("viewModel.cancelDeleteConfirmation()"))
    }
}

private extension String {
    func slice(from startMarker: String, through endMarker: String) -> String? {
        guard let start = range(of: startMarker),
              let end = range(of: endMarker, range: start.upperBound..<endIndex) else {
            return nil
        }
        return String(self[start.lowerBound..<end.lowerBound])
    }
}

@Suite("Full-screen loading recovery")
struct FullScreenLoadingRecoveryTests {
    @Test("High-resolution speed guidance appears only for edited previews")
    func editedPreviewGuidance() {
        #expect(
            FullScreenLoadingGuidance.message(
                isRenderingEdits: true,
                hasEdits: true
            ) == "Edited previews can take longer. Press E to turn off edits when faster high-resolution loading matters."
        )
        #expect(
            FullScreenLoadingGuidance.message(
                isRenderingEdits: false,
                hasEdits: true
            ) == nil
        )
        #expect(
            FullScreenLoadingGuidance.message(
                isRenderingEdits: true,
                hasEdits: false
            ) == nil
        )
    }

    @Test("Failure details identify the file, path, and preview mode")
    func failureDetails() {
        let url = URL(fileURLWithPath: "/Volumes/Archive/News Photos/frame 001.tiff")

        let editedFailure = FullScreenLoadFailure(url: url, isRenderingEdits: true)
        #expect(editedFailure.message == "Unable to load this image at high resolution.")
        #expect(editedFailure.details.contains("File: frame 001.tiff"))
        #expect(editedFailure.details.contains("Path: /Volumes/Archive/News Photos/frame 001.tiff"))
        #expect(editedFailure.details.contains("Preview mode: Edited"))

        let originalFailure = FullScreenLoadFailure(url: url, isRenderingEdits: false)
        #expect(originalFailure.details.contains("Preview mode: Original"))
    }

    @Test("FullScreenLoadRequest rejects pre-cancelled or superseded navigation tasks before touching state")
    func loadRequestGuardsRapidNavigation() {
        let photoA = URL(fileURLWithPath: "/tmp/photo-a.cr3")
        let photoB = URL(fileURLWithPath: "/tmp/photo-b.cr3")

        let reqAEdited = FullScreenLoadRequest(url: photoA, renderEdits: true)
        let reqBEdited = FullScreenLoadRequest(url: photoB, renderEdits: true)
        let reqAOriginal = FullScreenLoadRequest(url: photoA, renderEdits: false)

        #expect(FullScreenLoadRequest.shouldStart(requested: reqAEdited, current: reqAEdited, isTaskCancelled: false))
        // Pre-cancelled task targeting the same photo (e.g. A -> B -> A) must never clobber the live task.
        #expect(!FullScreenLoadRequest.shouldStart(requested: reqAEdited, current: reqAEdited, isTaskCancelled: true))
        // Superseded navigation target (B arrived before A's task ran) must be rejected.
        #expect(!FullScreenLoadRequest.shouldStart(requested: reqAEdited, current: reqBEdited, isTaskCancelled: false))
        // Superseded edit-mode toggle must be rejected.
        #expect(!FullScreenLoadRequest.shouldStart(requested: reqAEdited, current: reqAOriginal, isTaskCancelled: false))
    }

    @Test("FullScreenImageView binds Phase 2 cancellation and guards pre-cancelled loadImage calls")
    func rapidNavigationLoadLifecycleContract() throws {
        let workspace = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: workspace.appendingPathComponent(
                "Aagedal Photo Agent/Views/Browser/FullScreenImageView.swift"
            ),
            encoding: .utf8
        )

        #expect(source.contains(".onChange(of: loadRequest)"))
        #expect(source.contains("imageCache.prioritizeForegroundNavigation(to: newURL)"))
        #expect(source.contains(".task(id: loadRequest)"))
        #expect(source.contains("FullScreenLoadRequest.shouldStart("))

        let loadImageSection = try #require(source.slice(
            from: "private func loadImage() async",
            through: "private func loadFullResIfNeeded()"
        ))
        // Entry cancellation check runs before bumping renderGeneration or cancelling fullLoadTask.
        let entryGuard = try #require(loadImageSection.range(of: "guard !Task.isCancelled else { return }"))
        let generationBump = try #require(loadImageSection.range(of: "renderGeneration += 1"))
        #expect(entryGuard.lowerBound < generationBump.lowerBound)
        // Phase 2 is structurally bound to loadImage's cancellation so edited RAWs cancel on nav.
        #expect(loadImageSection.contains("await withTaskCancellationHandler"))
        #expect(loadImageSection.contains("phase2Task.cancel()"))
        #expect(loadImageSection.contains("decodedForegroundEditedPreview("))
    }
}

@Suite("Profile-derived rating and label menu shortcuts")
struct ProfileMenuShortcutTests {
    @Test("Built-in menus follow profile Command chords and leave bare typing to the browser")
    func builtInMenus() {
        let photoAgent = KeyboardShortcutProfiles.profile(for: .photoAgent)
        #expect(photoAgent.menuChord(for: .rating(1)) == nil)
        #expect(photoAgent.menuChord(for: .colorLabel(1)) == .init(key: "1", modifiers: .command))
        #expect(photoAgent.menuChord(for: .colorLabel(0)) == .init(key: "0", modifiers: .command))
        #expect(photoAgent.command(for: .init(key: "6")) == .labelRed)
        // Two shortcuts per command: Red keeps 6 and ⌘1, so bare S is free.
        #expect(photoAgent.command(for: .init(key: "s")) == nil)

        let bridge = KeyboardShortcutProfiles.profile(for: .bridgeLike)
        #expect(bridge.menuChord(for: .rating(1)) == .init(key: "1", modifiers: .command))
        #expect(bridge.menuChord(for: .colorLabel(1)) == .init(key: "1", modifiers: [.command, .option]))
        let photoMechanic = KeyboardShortcutProfiles.profile(for: .photoMechanicLike)
        #expect(photoMechanic.menuChord(for: .rating(1)) == nil)
        #expect(photoMechanic.menuChord(for: .colorLabel(1)) == .init(key: "1", modifiers: .command))
    }

    @Test("Ambiguous, bare and non-Command chords cannot become native menu equivalents")
    func unsafeMenuChords() {
        let commandOne = KeyboardShortcutChord(key: "1", modifiers: .command)
        let profile = KeyboardShortcutProfile(name: "Conflict", bindings: [
            .init(command: .rateOne, chord: .init(key: "1")),
            .init(command: .labelRed, chord: .init(key: "r", modifiers: .option)),
            .init(command: .rateOne, chord: commandOne),
            .init(command: .labelRed, chord: commandOne),
        ])
        #expect(profile.menuChord(for: .rating(1)) == nil)
        #expect(profile.menuChord(for: .colorLabel(1)) == nil)
    }

    @MainActor
    @Test("Menus reflect edited, removed and switched profile bindings without fixed defaults")
    func editedMenuChords() throws {
        let suite = "ProfileMenuShortcutTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let registry = KeyboardShortcutProfileRegistry(defaults: defaults)
        let commandOne = KeyboardShortcutChord(key: "1", modifiers: .command)
        #expect(registry.selectedProfile.menuChord(for: .colorLabel(1)) == commandOne)
        #expect(registry.reassign(commandOne, to: .rateOne, slot: 1) == nil)
        #expect(registry.selectedProfile.menuChord(for: .rating(1)) == commandOne)
        #expect(registry.selectedProfile.menuChord(for: .colorLabel(1)) == nil)
        registry.remove(commandOne)
        #expect(registry.selectedProfile.menuChord(for: .rating(1)) == nil)
        registry.applyPreset(named: KeyboardShortcutPreset.bridgeLike.displayName)
        #expect(registry.selectedProfile.menuChord(for: .rating(1)) == commandOne)
        #expect(registry.selectedProfile.menuChord(for: .colorLabel(1)) == .init(
            key: "1", modifiers: [.command, .option]))
    }
}


@Suite("Develop keyboard window ownership")
@MainActor
struct DevelopKeyboardWindowOwnershipTests {
    @Test("Only the retained owning key window may drive Develop shortcuts")
    func keyWindowOwnership() {
        let reference = DevelopKeyboardWindowReference()
        let owner = KeyboardOwnershipWindow(contentRect: .zero, styleMask: .borderless,
                                             backing: .buffered, defer: true)
        let settings = KeyboardOwnershipWindow(contentRect: .zero, styleMask: .borderless,
                                                backing: .buffered, defer: true)
        #expect(!reference.ownsKeyEvent(in: nil))
        #expect(!reference.ownsKeyEvent(in: owner))
        reference.window = owner
        #expect(reference.ownsKeyEvent(in: owner))
        #expect(!reference.ownsKeyEvent(in: settings))
        #expect(!reference.ownsKeyEvent(in: nil))
        owner.simulatedKeyWindow = false
        #expect(!reference.ownsKeyEvent(in: owner))
    }


}

@MainActor
private final class KeyboardOwnershipWindow: NSWindow {
    var simulatedKeyWindow = true
    override var isKeyWindow: Bool { simulatedKeyWindow }
}

@Suite("Native shortcut event normalization")
@MainActor
struct NativeShortcutEventNormalizationTests {
    @Test("Shifted numeric events retain their logical key and separate modifiers")
    func shiftedNumber() throws {
        let seed = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero,
            modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
            characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 25))
        let base = try #require(seed.characters(byApplyingModifiers: []))
        let shifted = try #require(seed.characters(byApplyingModifiers: .shift))
        let event = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero,
            modifierFlags: [.command, .shift], timestamp: 0, windowNumber: 0, context: nil,
            characters: shifted, charactersIgnoringModifiers: shifted, isARepeat: false, keyCode: 25))
        let chord = try #require(KeyboardShortcutChord(event: event))
        #expect(chord == .init(key: base, modifiers: [.command, .shift]))
    }

    @Test("Forward and backward Delete retain distinct native menu equivalents")
    func forwardDelete() {
        let forward = KeyboardShortcutChord(key: "\u{f728}", modifiers: [.control, .option])
        let backward = KeyboardShortcutChord(key: "\u{7f}", modifiers: [.control, .option])
        #expect(forward != backward)
        #expect(forward.key == "forwarddelete")
        #expect(backward.key == "delete")
        #expect(forward.swiftUIShortcut?.key == .deleteForward)
        #expect(backward.swiftUIShortcut?.key == .delete)
    }
}

@Suite("Isolated native menu shortcut matching")
@MainActor
struct NativeMenuShortcutMatchingTests {
    @Test("Command-letter profile equivalents invoke their isolated menu action")
    func commandLetter() throws {
        try assertSingleMenuInvocation(chord: .init(key: "l", modifiers: .command),
                                       keyCode: 37)
    }

    @Test("Shift-Command-letter equivalents retain native menu behavior")
    func shiftedLetter() throws {
        try assertSingleMenuInvocation(chord: .init(key: "l", modifiers: [.command, .shift]),
                                       keyCode: 37)
    }

    @Test("Logical Shift-Command-number equivalents match shifted event characters")
    func shiftedNumberMenuEquivalent() throws {
        // Retranslation uses the current input source: Shift-9 is '(' on US,
        // but ')' on Norwegian. Do not construct an impossible mixed-layout event.
        let seed = try #require(NSEvent.keyEvent(with: .keyDown, location: .zero,
            modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
            characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 25))
        let base = try #require(seed.characters(byApplyingModifiers: []))
        try assertSingleMenuInvocation(chord: .init(key: base, modifiers: [.command, .shift]),
                                       keyCode: 25)
    }

    @Test("Forward Delete profile equivalents invoke a distinct native menu action")
    func forwardDeleteMenuEquivalent() throws {
        try assertSingleMenuInvocation(chord: .init(key: "forwarddelete", modifiers: [.control, .option]),
                                       keyCode: 117)
    }

    private func assertSingleMenuInvocation(chord: KeyboardShortcutChord,
                                            keyCode: UInt16) throws {
        let shortcut = try #require(chord.swiftUIShortcut)
        let target = IsolatedShortcutMenuTarget()
        let menu = NSHostingMenu(rootView: Button("Count invocation") {
            target.invoke(nil)
        }.keyboardShortcut(shortcut))
        menu.update()
        #expect(menu.items.count == 1)
        // CGEvent-backed NSEvents populate both character fields as macOS does.
        // With Command+Shift, characters can be lowercase/base while
        // charactersIgnoringModifiers retains Shift. No input is posted.
        let cgEvent = try #require(CGEvent(keyboardEventSource: nil, virtualKey: keyCode, keyDown: true))
        var flags: CGEventFlags = []
        if shortcut.modifiers.contains(.command) { flags.insert(.maskCommand) }
        if shortcut.modifiers.contains(.option) { flags.insert(.maskAlternate) }
        if shortcut.modifiers.contains(.control) { flags.insert(.maskControl) }
        if shortcut.modifiers.contains(.shift) { flags.insert(.maskShift) }
        cgEvent.flags = flags
        let event = try #require(NSEvent(cgEvent: cgEvent))
        #expect(KeyboardShortcutChord(event: event) == chord)

        #expect(target.invocationCount == 0)
        #expect(menu.performKeyEquivalent(with: event))
        #expect(target.invocationCount == 1)
    }
}

@MainActor
private final class IsolatedShortcutMenuTarget: NSObject {
    private(set) var invocationCount = 0

    @objc func invoke(_ sender: Any?) {
        invocationCount += 1
    }
}

@Suite("Workspace event window ownership")
@MainActor
struct WorkspaceEventWindowOwnershipTests {
    @Test("Workspace owns only its current key window, excluding Settings and unrelated workspaces")
    func windowOwnership() {
        let reference = WorkspaceEventWindowReference()
        let owner = makeWindow()
        let settings = makeWindow()
        let unrelated = makeWindow()
        #expect(!reference.ownsEvent(in: nil, modalWindow: nil))
        #expect(!reference.ownsEvent(in: owner, modalWindow: nil))
        reference.window = owner
        #expect(reference.ownsEvent(in: owner, modalWindow: nil))
        #expect(!reference.ownsEvent(in: settings, modalWindow: nil))
        #expect(!reference.ownsEvent(in: unrelated, modalWindow: nil))
        owner.simulatedKeyWindow = false
        #expect(!reference.ownsEvent(in: owner, modalWindow: nil))
    }

    @Test("Modal panels, attached sheets and sheet-owned workspaces retain their key events")
    func sheetAndModalOwnership() {
        let reference = WorkspaceEventWindowReference()
        let owner = makeWindow()
        let sheet = makeWindow()
        reference.window = owner
        #expect(reference.ownsEvent(in: owner, modalWindow: nil))
        #expect(!reference.ownsEvent(in: owner, modalWindow: sheet))
        owner.simulatedAttachedSheet = sheet
        #expect(!reference.ownsEvent(in: owner, modalWindow: nil))
        #expect(!reference.ownsEvent(in: sheet, modalWindow: nil))
        owner.simulatedAttachedSheet = nil
        owner.simulatedSheetParent = sheet
        #expect(!reference.ownsEvent(in: owner, modalWindow: nil))
        owner.simulatedSheetParent = nil
        #expect(reference.ownsEvent(in: owner, modalWindow: nil))
    }

    private func makeWindow() -> CaptionOwnershipTestWindow {
        CaptionOwnershipTestWindow(contentRect: .zero, styleMask: .borderless, backing: .buffered, defer: true)
    }
}

@MainActor
private final class CaptionOwnershipTestWindow: NSWindow {
    var simulatedKeyWindow = true
    var simulatedAttachedSheet: NSWindow?
    var simulatedSheetParent: NSWindow?
    override var isKeyWindow: Bool { simulatedKeyWindow }
    override var attachedSheet: NSWindow? { simulatedAttachedSheet }
    override var sheetParent: NSWindow? { simulatedSheetParent }
}

@Suite("Full-screen native macOS Space compatibility & face preview selection")
@MainActor
struct FullScreenWindowSpaceAndFacePreviewTests {
    @Test("Full-screen preview uses auxiliary Space behavior and sits above statusBar without eclipsing popups")
    func fullScreenBehaviorAllowsActiveNativeFullScreenSpace() {
        let behavior = FullScreenWindowBehavior.collectionBehavior
        #expect(behavior.contains(.fullScreenAuxiliary))
        #expect(behavior.contains(.moveToActiveSpace))
        #expect(behavior.contains(.ignoresCycle))
        #expect(!behavior.contains(.fullScreenPrimary))
        #expect(FullScreenWindowBehavior.windowLevel.rawValue > NSWindow.Level.statusBar.rawValue)
        #expect(FullScreenWindowBehavior.windowLevel.rawValue < NSWindow.Level.popUpMenu.rawValue)

        // Regular Desktop Space: hide menu bar & dock.
        let desktopOptions = FullScreenWindowBehavior.presentationOptions(for: [])
        #expect(desktopOptions?.contains(.hideMenuBar) == true)
        #expect(desktopOptions?.contains(.hideDock) == true)

        // Native macOS Full Screen Space: leave presentation options untouched to avoid AppKit exception.
        let nativeFullScreenOptions = FullScreenWindowBehavior.presentationOptions(
            for: [.fullScreen, .autoHideMenuBar, .autoHideDock]
        )
        #expect(nativeFullScreenOptions == nil)
    }

    @Test("Full-screen preview frame stays below the MacBook notch in native macOS Full Screen")
    func fullScreenWindowFrameRespectsNotchInNativeFullScreen() {
        let notchedScreen = NSRect(x: 0, y: 0, width: 1512, height: 982)
        let nativeHostBelowNotch = NSRect(x: 0, y: 0, width: 1512, height: 945)

        // Native Full Screen on a notched MacBook trims the 37 pt notch band so top HUD pills
        // and the top edge of the photo are never clipped beneath the camera housing.
        let nativeNotchedFrame = FullScreenWindowBehavior.windowFrame(
            forScreenFrame: notchedScreen,
            safeAreaTopInset: 37,
            hostWindowFrame: nativeHostBelowNotch,
            isHostNativeFullScreen: true
        )
        #expect(nativeNotchedFrame == NSRect(x: 0, y: 0, width: 1512, height: 945))

        // Native Full Screen with a persistent menu bar taller than safeAreaTopInset respects
        // the host window's top inset so labels clear the menu bar as well.
        let externalScreen = NSRect(x: 0, y: 0, width: 2560, height: 1440)
        let hostBelowMenuBar = NSRect(x: 0, y: 0, width: 2560, height: 1416)
        let persistentMenuBarFrame = FullScreenWindowBehavior.windowFrame(
            forScreenFrame: externalScreen,
            safeAreaTopInset: 0,
            hostWindowFrame: hostBelowMenuBar,
            isHostNativeFullScreen: true
        )
        #expect(persistentMenuBarFrame == NSRect(x: 0, y: 0, width: 2560, height: 1416))

        // Native Full Screen on a non-notched display with auto-hidden menu bar uses full screen.
        let nonNotchedNativeFrame = FullScreenWindowBehavior.windowFrame(
            forScreenFrame: externalScreen,
            safeAreaTopInset: 0,
            hostWindowFrame: externalScreen,
            isHostNativeFullScreen: true
        )
        #expect(nonNotchedNativeFrame == externalScreen)

        // Regular Desktop Space fills the full screen frame so the areas beside the notch stay black.
        let desktopHostWindow = NSRect(x: 100, y: 80, width: 1200, height: 760)
        let desktopFrame = FullScreenWindowBehavior.windowFrame(
            forScreenFrame: notchedScreen,
            safeAreaTopInset: 37,
            hostWindowFrame: desktopHostWindow,
            isHostNativeFullScreen: false
        )
        #expect(desktopFrame == notchedScreen)
    }

    @Test("FullScreenLoadingIndicatorState surfaces edit rendering progress while placeholders or stale modes are visible")
    func fullScreenLoadingIndicatorState() {
        // Cold load with nothing displayed yet -> standard cold overlay, no badge spinner.
        let cold = FullScreenLoadingIndicatorState.resolve(
            isVideo: false,
            hasFailure: false,
            hasDisplayedCurrentURL: false,
            isRenderingFullPreview: true,
            displayedImageMatchesEditMode: false,
            renderEdits: true,
            hasEdits: true
        )
        #expect(cold == .loadingCold)
        #expect(cold.centerOverlayText == "Loading…")
        #expect(!cold.showsBadgeSpinner)

        // Unedited thumbnail shown while edited RAW is still rendering -> both center overlay
        // ("Rendering edits…") and top-left badge spinner are shown.
        let stalePlaceholder = FullScreenLoadingIndicatorState.resolve(
            isVideo: false,
            hasFailure: false,
            hasDisplayedCurrentURL: true,
            isRenderingFullPreview: true,
            displayedImageMatchesEditMode: false,
            renderEdits: true,
            hasEdits: true
        )
        #expect(stalePlaceholder == .renderingEdits(showsCenterOverlay: true))
        #expect(stalePlaceholder.centerOverlayText == "Rendering edits…")
        #expect(stalePlaceholder.showsBadgeSpinner)

        // Edited thumbnail already on screen while retina RAW sharpens -> no center blocker,
        // subtle spinner in the top-left badge.
        let upgradingEditedThumb = FullScreenLoadingIndicatorState.resolve(
            isVideo: false,
            hasFailure: false,
            hasDisplayedCurrentURL: true,
            isRenderingFullPreview: true,
            displayedImageMatchesEditMode: true,
            renderEdits: true,
            hasEdits: true
        )
        #expect(upgradingEditedThumb == .renderingEdits(showsCenterOverlay: false))
        #expect(upgradingEditedThumb.centerOverlayText == nil)
        #expect(upgradingEditedThumb.showsBadgeSpinner)

        // Toggled E off while original loads -> center overlay + badge spinner for original.
        let loadingOriginal = FullScreenLoadingIndicatorState.resolve(
            isVideo: false,
            hasFailure: false,
            hasDisplayedCurrentURL: true,
            isRenderingFullPreview: true,
            displayedImageMatchesEditMode: false,
            renderEdits: false,
            hasEdits: true
        )
        #expect(loadingOriginal == .loadingOriginal(showsCenterOverlay: true))
        #expect(loadingOriginal.centerOverlayText == "Loading original…")
        #expect(loadingOriginal.showsBadgeSpinner)

        // Completed retina render -> idle.
        let complete = FullScreenLoadingIndicatorState.resolve(
            isVideo: false,
            hasFailure: false,
            hasDisplayedCurrentURL: true,
            isRenderingFullPreview: false,
            displayedImageMatchesEditMode: true,
            renderEdits: true,
            hasEdits: true
        )
        #expect(complete == .idle)
        #expect(complete.centerOverlayText == nil)
        #expect(!complete.showsBadgeSpinner)
        #expect(complete.compactStatusText == nil)

        // Unedited thumbnail while high-resolution image is still loading -> compact corner indicator only.
        let uneditedHiRes = FullScreenLoadingIndicatorState.resolve(
            isVideo: false,
            hasFailure: false,
            hasDisplayedCurrentURL: true,
            isRenderingFullPreview: true,
            displayedImageMatchesEditMode: true,
            renderEdits: true,
            hasEdits: false
        )
        #expect(uneditedHiRes == .loadingHighResolution)
        #expect(uneditedHiRes.centerOverlayText == nil)
        #expect(uneditedHiRes.showsBadgeSpinner)
        #expect(uneditedHiRes.compactStatusText == "Loading high-res…")

        // Hidden-overlay loading feedback stays active for edited, unedited, zoom hires, and video loads,
        // and disappears cleanly once the sharp image is loaded.
        #expect(
            FullScreenLoadingIndicatorState.hiddenOverlayLoadingText(
                isVideo: false,
                isVideoLoading: false,
                imageState: upgradingEditedThumb,
                isLoadingHires: false,
                zoomScale: 1.0
            ) == "Rendering edits…"
        )
        #expect(
            FullScreenLoadingIndicatorState.hiddenOverlayLoadingText(
                isVideo: false,
                isVideoLoading: false,
                imageState: uneditedHiRes,
                isLoadingHires: false,
                zoomScale: 1.0
            ) == "Loading high-res…"
        )
        #expect(
            FullScreenLoadingIndicatorState.hiddenOverlayLoadingText(
                isVideo: false,
                isVideoLoading: false,
                imageState: complete,
                isLoadingHires: true,
                zoomScale: 2.0
            ) == "Loading hires…"
        )
        #expect(
            FullScreenLoadingIndicatorState.hiddenOverlayLoadingText(
                isVideo: false,
                isVideoLoading: false,
                imageState: complete,
                isLoadingHires: false,
                zoomScale: 1.0
            ) == nil
        )
        #expect(
            FullScreenLoadingIndicatorState.hiddenOverlayLoadingText(
                isVideo: true,
                isVideoLoading: true,
                imageState: .idle,
                isLoadingHires: false,
                zoomScale: 1.0
            ) == "Loading video…"
        )
    }

    @Test("FaceSelectionState preview target resolves focused face for single and multi-select")
    func faceSelectionPreviewTargetResolution() {
        let state = FaceSelectionState()
        let faceA = UUID()
        let faceB = UUID()
        let faceC = UUID()

        #expect(state.previewTargetFaceID == nil)

        state.selectFace(faceA)
        #expect(state.previewTargetFaceID == faceA)

        // Extending selection should preview the focused face rather than silently refusing.
        state.extendSelection(to: faceC, allFaces: [faceA, faceB, faceC])
        #expect(state.selectedFaceIDs.count == 3)
        #expect(state.previewTargetFaceID == faceC)

        // If focused face is removed from selection, fall back to a remaining selected face.
        state.selectedFaceIDs.remove(faceC)
        #expect(state.previewTargetFaceID != nil)
        #expect(state.selectedFaceIDs.contains(state.previewTargetFaceID!))
    }

    @Test("FullScreenWindow intercepts Cmd+W performClose and blocks Cmd+M miniaturize")
    func fullScreenWindowInterceptsCloseAndBlocksMiniaturize() {
        let window = FullScreenWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 200),
            styleMask: [.borderless],
            backing: .buffered,
            defer: true
        )
        #expect(window.canBecomeKey)
        #expect(!window.canBecomeMain)

        let closeItem = NSMenuItem(title: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        let minItem = NSMenuItem(title: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        #expect(window.validateUserInterfaceItem(closeItem))
        #expect(!window.validateUserInterfaceItem(minItem))

        var dismissed = false
        window.onDismiss = { dismissed = true }
        window.performClose(nil)
        #expect(dismissed)
    }

    @Test("FullScreenDismissalPolicy avoids Space snap-back and preserves live non-button responders")
    func fullScreenDismissalPolicyGuards() {
        #expect(FullScreenDismissalPolicy.shouldRestoreReturnWindow(
            restoreFocus: true, appIsActive: true, returnWindowVisible: true, returnWindowOnActiveSpace: true
        ))
        #expect(!FullScreenDismissalPolicy.shouldRestoreReturnWindow(
            restoreFocus: false, appIsActive: true, returnWindowVisible: true, returnWindowOnActiveSpace: true
        ))
        #expect(!FullScreenDismissalPolicy.shouldRestoreReturnWindow(
            restoreFocus: true, appIsActive: false, returnWindowVisible: true, returnWindowOnActiveSpace: true
        ))
        #expect(!FullScreenDismissalPolicy.shouldRestoreReturnWindow(
            restoreFocus: true, appIsActive: true, returnWindowVisible: true, returnWindowOnActiveSpace: false
        ))

        let host = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200),
                            styleMask: [.titled], backing: .buffered, defer: true)
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 300, height: 200))
        let sidebarView = NSView(frame: NSRect(x: 0, y: 0, width: 100, height: 200))
        let toolbarButton = NSButton(title: "Preview", target: nil, action: nil)
        container.addSubview(sidebarView)
        container.addSubview(toolbarButton)
        host.contentView = container

        #expect(FullScreenDismissalPolicy.shouldRestoreSpecificResponder(sidebarView, in: host))
        #expect(!FullScreenDismissalPolicy.shouldRestoreSpecificResponder(toolbarButton, in: host))
        #expect(!FullScreenDismissalPolicy.shouldRestoreSpecificResponder(host, in: host))
        #expect(!FullScreenDismissalPolicy.shouldRestoreSpecificResponder(nil, in: host))
    }

    @Test("Full-screen scroll-wheel zoom uses reduced symmetric step sizes")
    func fullScreenScrollZoomSensitivity() {
        #expect(FullScreenZoomBehavior.scrollZoomSensitivity == 0.01)

        let zoomIn = FullScreenZoomBehavior.scrollZoomFactor(forDelta: 10)
        let zoomOut = FullScreenZoomBehavior.scrollZoomFactor(forDelta: -10)
        #expect(abs(zoomIn - exp(0.1)) < 0.0001)
        #expect(abs(zoomIn * zoomOut - 1.0) < 0.0001)
        #expect(FullScreenZoomBehavior.scrollZoomFactor(forDelta: -500) > 0)
    }

    @Test("FullScreenWindow holds D to disable edits, ignores repeats/modified/video D, and releases on keyUp or resignKey")
    func fullScreenHoldDisableEdits() throws {
        let window = FullScreenWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.borderless],
            backing: .buffered,
            defer: true
        )
        var beginCount = 0
        var endCount = 0
        var videoActive = false
        window.isVideoActive = { videoActive }
        window.onBeginHoldDisableEdits = { beginCount += 1 }
        window.onEndHoldDisableEdits = { endCount += 1 }

        func keyEvent(_ type: NSEvent.EventType, modifiers: NSEvent.ModifierFlags = [], isRepeat: Bool = false) throws -> NSEvent {
            try #require(NSEvent.keyEvent(
                with: type,
                location: .zero,
                modifierFlags: modifiers,
                timestamp: 1,
                windowNumber: window.windowNumber,
                context: nil,
                characters: "d",
                charactersIgnoringModifiers: "d",
                isARepeat: isRepeat,
                keyCode: 2
            ))
        }

        // Initial press begins hold; key repeat does not re-trigger.
        window.keyDown(with: try keyEvent(.keyDown))
        window.keyDown(with: try keyEvent(.keyDown, isRepeat: true))
        #expect(beginCount == 1)
        #expect(endCount == 0)

        // Release ends hold even if a modifier is held during release.
        window.keyUp(with: try keyEvent(.keyUp, modifiers: [.shift]))
        #expect(endCount == 1)

        // Modified Cmd+D does not begin hold.
        window.keyDown(with: try keyEvent(.keyDown, modifiers: [.command]))
        #expect(beginCount == 1)

        // Video playback does not begin hold.
        videoActive = true
        window.keyDown(with: try keyEvent(.keyDown))
        #expect(beginCount == 1)

        // Losing key focus always clears any active hold.
        videoActive = false
        window.keyDown(with: try keyEvent(.keyDown))
        #expect(beginCount == 2)
        window.resignKey()
        #expect(endCount == 2)
    }

    @Test("FullScreenWindow holds M for uncropped before preview on photos while keeping M for video mute")
    func fullScreenHoldBeforeMKey() throws {
        let window = FullScreenWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.borderless],
            backing: .buffered,
            defer: true
        )
        var beginBeforeCount = 0
        var endBeforeCount = 0
        var videoMuteCount = 0
        var videoActive = false
        window.isVideoActive = { videoActive }
        window.onBeginHoldBefore = { beginBeforeCount += 1 }
        window.onEndHoldBefore = { endBeforeCount += 1 }
        window.onToggleVideoMute = { videoMuteCount += 1 }

        func keyEvent(_ type: NSEvent.EventType, modifiers: NSEvent.ModifierFlags = [], isRepeat: Bool = false) throws -> NSEvent {
            try #require(NSEvent.keyEvent(
                with: type,
                location: .zero,
                modifierFlags: modifiers,
                timestamp: 1,
                windowNumber: window.windowNumber,
                context: nil,
                characters: "m",
                charactersIgnoringModifiers: "m",
                isARepeat: isRepeat,
                keyCode: 46
            ))
        }

        // Photo mode: press begins hold, repeat ignored, keyUp ends hold even with modifier.
        window.keyDown(with: try keyEvent(.keyDown))
        window.keyDown(with: try keyEvent(.keyDown, isRepeat: true))
        #expect(beginBeforeCount == 1)
        #expect(endBeforeCount == 0)
        #expect(videoMuteCount == 0)

        window.keyUp(with: try keyEvent(.keyUp, modifiers: [.shift]))
        #expect(endBeforeCount == 1)

        // Modified Cmd+M does not begin hold.
        window.keyDown(with: try keyEvent(.keyDown, modifiers: [.command]))
        #expect(beginBeforeCount == 1)

        // Video mode: bare M toggles video mute instead of triggering photo Before preview.
        videoActive = true
        window.keyDown(with: try keyEvent(.keyDown))
        #expect(videoMuteCount == 1)
        #expect(beginBeforeCount == 1)

        // Photo mode: resignKey releases any active M hold.
        videoActive = false
        window.keyDown(with: try keyEvent(.keyDown))
        #expect(beginBeforeCount == 2)
        window.resignKey()
        #expect(endBeforeCount == 2)
    }

    @Test("FullScreenEditRenderMode resolves M/D/E priority and projects crop-only settings matching Develop")
    func fullScreenEditRenderModeAndProjection() {
        #expect(FullScreenEditRenderMode.resolve(renderEdits: true, isHoldingBefore: false, isHoldingMuteDevelop: false) == .edited)
        #expect(FullScreenEditRenderMode.resolve(renderEdits: true, isHoldingBefore: false, isHoldingMuteDevelop: true) == .cropOnly)
        #expect(FullScreenEditRenderMode.resolve(renderEdits: true, isHoldingBefore: true, isHoldingMuteDevelop: false) == .original)
        // Holding M overrides D so uncropped Before always wins (matching Develop).
        #expect(FullScreenEditRenderMode.resolve(renderEdits: true, isHoldingBefore: true, isHoldingMuteDevelop: true) == .original)
        // When E is toggled off, both holds stay on original.
        #expect(FullScreenEditRenderMode.resolve(renderEdits: false, isHoldingBefore: false, isHoldingMuteDevelop: true) == .original)
        #expect(FullScreenEditRenderMode.resolve(renderEdits: false, isHoldingBefore: true, isHoldingMuteDevelop: false) == .original)

        #expect(FullScreenEditRenderMode.edited.keepsCrop)
        #expect(FullScreenEditRenderMode.cropOnly.keepsCrop)
        #expect(!FullScreenEditRenderMode.original.keepsCrop)

        // Cropped + develop photo: D strips develop adjustments while keeping crop and HDR mode.
        var editedAndCropped = CameraRawSettings()
        editedAndCropped.exposure2012 = 1.5
        editedAndCropped.contrast2012 = 25
        editedAndCropped.saturation = -15
        editedAndCropped.clarity2012 = 20
        editedAndCropped.hdrEditMode = 1
        editedAndCropped.crop = CameraRawCrop(top: 0.1, left: 0.1, bottom: 0.9, right: 0.9, angle: 1.5, hasCrop: true)

        let cropOnlyProjected = FullScreenEditRenderMode.cropOnly.projectedSettings(
            from: editedAndCropped,
            isNativeHDR: false
        )
        #expect(cropOnlyProjected != nil)
        #expect(cropOnlyProjected?.crop == editedAndCropped.crop)
        #expect(cropOnlyProjected?.hdrEditMode == 1)
        #expect(cropOnlyProjected?.exposure2012 == nil)
        #expect(cropOnlyProjected?.contrast2012 == nil)
        #expect(cropOnlyProjected?.saturation == nil)
        #expect(cropOnlyProjected?.clarity2012 == nil)
        #expect(FullScreenEditRenderMode.original.projectedSettings(from: editedAndCropped, isNativeHDR: false) == nil)

        // Uncropped develop-only photo: D collapses to nil so it reuses the cached original bitmap.
        var developOnly = CameraRawSettings()
        developOnly.exposure2012 = 1.2
        developOnly.vibrance = 30
        #expect(FullScreenEditRenderMode.cropOnly.projectedSettings(from: developOnly, isNativeHDR: false) == nil)

        // Crop-only photo: .edited and .cropOnly project identically so no second render is needed.
        var cropOnly = CameraRawSettings()
        cropOnly.crop = CameraRawCrop(top: 0.2, left: 0.2, bottom: 0.8, right: 0.8, angle: 0, hasCrop: true)
        #expect(
            FullScreenEditRenderMode.cropOnly.projectedSettings(from: cropOnly, isNativeHDR: false)
                == FullScreenEditRenderMode.edited.projectedSettings(from: cropOnly, isNativeHDR: false)
        )

        // Load requests and loading indicator distinguish .cropOnly from .edited and .original.
        let url = URL(fileURLWithPath: "/tmp/cropped.cr3")
        let reqEdited = FullScreenLoadRequest(url: url, editRenderMode: .edited)
        let reqCropOnly = FullScreenLoadRequest(url: url, editRenderMode: .cropOnly)
        let reqOriginal = FullScreenLoadRequest(url: url, editRenderMode: .original)
        #expect(reqEdited != reqCropOnly)
        #expect(reqCropOnly != reqOriginal)

        let mutingState = FullScreenLoadingIndicatorState.resolve(
            isVideo: false,
            hasFailure: false,
            hasDisplayedCurrentURL: true,
            isRenderingFullPreview: true,
            displayedImageMatchesEditMode: false,
            editRenderMode: .cropOnly,
            hasEdits: true
        )
        #expect(mutingState == .mutingEdits(showsCenterOverlay: true))
        #expect(mutingState.centerOverlayText == "Muting edits…")
        #expect(mutingState.showsBadgeSpinner)
    }

    @Test("FullScreenImageView persists overlay visibility across sessions")
    func fullScreenOverlayVisibilityIsPersisted() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let source = try String(
            contentsOf: root.appendingPathComponent("Aagedal Photo Agent/Views/Browser/FullScreenImageView.swift"),
            encoding: .utf8
        )
        #expect(source.contains("@AppStorage(UserDefaultsKeys.fullScreenHideOverlays) private var hideOverlays = false"))
    }

    @MainActor
    @Test("FullScreenWindow releases hold-D and hold-M on keyUp even when firstResponder swallows keyUp")
    func fullScreenWindowReleasesHoldOnSwallowedKeyUp() throws {
        final class KeyUpSwallowingView: NSView {
            override var acceptsFirstResponder: Bool { true }
            override func keyUp(with event: NSEvent) {
                // Mirrors NSHostingView consuming keyUp without calling super.keyUp(with:).
            }
        }

        let window = FullScreenWindow(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 200),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        let swallowingView = KeyUpSwallowingView(frame: NSRect(x: 0, y: 0, width: 200, height: 200))
        window.contentView = swallowingView
        window.makeFirstResponder(swallowingView)

        var endedD = 0
        var endedM = 0
        window.onEndHoldDisableEdits = { endedD += 1 }
        window.onEndHoldBefore = { endedM += 1 }

        let keyUpD = try #require(NSEvent.keyEvent(
            with: .keyUp,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "d",
            charactersIgnoringModifiers: "d",
            isARepeat: false,
            keyCode: 2
        ))
        let keyUpM = try #require(NSEvent.keyEvent(
            with: .keyUp,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: "m",
            charactersIgnoringModifiers: "m",
            isARepeat: false,
            keyCode: 46
        ))

        window.sendEvent(keyUpD)
        window.sendEvent(keyUpM)

        #expect(endedD == 1)
        #expect(endedM == 1)
    }
}
