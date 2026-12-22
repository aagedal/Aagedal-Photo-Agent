import CoreGraphics
import Testing
@testable import Aagedal_Photo_Agent

@Suite("Analysis scope selection")
struct AnalysisScopeSelectionTests {
    @Test("analysis scopes default to all four expanded and persist collapse and reorder state")
    func analysisScopeCollapseAndReorderPersistence() {
        // Empty/uninitialized raw falls back to all four scopes expanded.
        #expect(
            AnalysisScopeWorkspace.decodeModes("") == [
                .waveform, .vectorscope, .parade, .chromaticity,
            ]
        )

        // Collapsing all scopes encodes cleanly and decodes back to empty.
        let collapsedRaw = AnalysisScopeWorkspace.encodeModes([])
        #expect(AnalysisScopeWorkspace.decodeModes(collapsedRaw).isEmpty)

        // Partial expanded set round-trips cleanly.
        let partialRaw = AnalysisScopeWorkspace.encodeModes([.waveform, .chromaticity])
        #expect(Set(AnalysisScopeWorkspace.decodeModes(partialRaw)) == [.waveform, .chromaticity])

        // Reordering preserves all four scopes without duplicates and round-trips through storage.
        let initial = AnalysisScopeWorkspace.decodeOrder("")
        #expect(initial == [.waveform, .vectorscope, .parade, .chromaticity])

        let moved = AnalysisScopeWorkspace.reordered(
            initial,
            moving: .parade,
            to: .waveform
        )
        #expect(moved == [.parade, .waveform, .vectorscope, .chromaticity])

        let encoded = AnalysisScopeWorkspace.encodeOrder(moved)
        #expect(AnalysisScopeWorkspace.decodeOrder(encoded) == moved)
    }

    @Test("detached scope sizing keeps vectorscope and chromaticity square while waveforms fill")
    func detachedScopeSizing() {
        let available = CGSize(width: 900, height: 500)
        #expect(
            DetachedScopeSizing.contentSize(mode: .waveform, availableSize: available)
                == available
        )
        #expect(
            DetachedScopeSizing.contentSize(mode: .parade, availableSize: available)
                == available
        )
        #expect(
            DetachedScopeSizing.contentSize(mode: .vectorscope, availableSize: available)
                == CGSize(width: 500, height: 500)
        )
        #expect(
            DetachedScopeSizing.contentSize(mode: .chromaticity, availableSize: available)
                == CGSize(width: 500, height: 500)
        )
    }

    @MainActor
    @Test("analysis detached scope source tracks full image and selection crop updates")
    func detachedSourceTracking() throws {
        let colorSpace = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(
            CGContext(
                data: nil,
                width: 80,
                height: 60,
                bitsPerComponent: 8,
                bytesPerRow: 80 * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        )
        let image = try #require(context.makeImage())
        let source = AnalysisDetachedScopeSource()

        source.update(fullImage: image, selectedRegion: nil)
        #expect(source.fullImage === image)
        #expect(source.selectedImage == nil)
        let revAfterFull = source.fullImageRevision
        let selRevBeforeCrop = source.selectedImageRevision

        source.update(
            fullImage: image,
            selectedRegion: CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
        )
        #expect(source.fullImageRevision == revAfterFull)
        #expect(source.selectedImageRevision > selRevBeforeCrop)
        #expect(source.selectedImage?.width == 40)
        #expect(source.selectedImage?.height == 30)

        source.update(fullImage: image, selectedRegion: nil)
        #expect(source.selectedImage == nil)

        source.clear()
        #expect(source.fullImage == nil)
        #expect(source.selectedImage == nil)
    }

    @MainActor
    @Test("detached scope window manager tracks open and close state per context")
    func detachedScopeWindowManagerLifecycle() {
        let manager = DetachedScopeWindowManager(persistsWindowFrames: false)
        let scopeVM = ScopeViewModel(scopeMode: .waveform, persistsScopeMode: false)
        let analysisSource = AnalysisDetachedScopeSource()

        let developID = DetachedScopeWindowID(context: .develop, mode: .waveform)
        let analysisID = DetachedScopeWindowID(context: .analysisFullImage, mode: .vectorscope)
        let selectionID = DetachedScopeWindowID(context: .analysisSelection, mode: .waveform)

        #expect(!manager.isOpen(developID))

        manager.openDevelopScope(mode: .waveform, scopeViewModel: scopeVM)
        manager.openAnalysisScope(mode: .vectorscope, isSelection: false, source: analysisSource)
        manager.openAnalysisScope(mode: .waveform, isSelection: true, source: analysisSource)

        #expect(manager.isOpen(developID))
        #expect(manager.isOpen(analysisID))
        #expect(manager.isOpen(selectionID))

        manager.closeAll(in: .analysisSelection)
        #expect(!manager.isOpen(selectionID))
        #expect(manager.isOpen(analysisID))
        #expect(manager.isOpen(developID))

        manager.close(developID)
        #expect(!manager.isOpen(developID))
        #expect(manager.isOpen(analysisID))

        manager.closeAll()
        #expect(manager.openWindowIDs.isEmpty)
    }

    @Test("drag selection is direction independent and clamped")
    func normalizedSelection() throws {
        let forward = try #require(
            AnalysisScopeSelection.normalizedRect(
                from: CGPoint(x: 0.2, y: 0.3),
                to: CGPoint(x: 0.8, y: 0.9)
            )
        )
        let reverse = try #require(
            AnalysisScopeSelection.normalizedRect(
                from: CGPoint(x: 0.8, y: 0.9),
                to: CGPoint(x: 0.2, y: 0.3)
            )
        )
        #expect(forward == reverse)
        #expect(abs(forward.minX - 0.2) < 0.000_001)
        #expect(abs(forward.minY - 0.3) < 0.000_001)
        #expect(abs(forward.width - 0.6) < 0.000_001)
        #expect(abs(forward.height - 0.6) < 0.000_001)

        let clamped = try #require(
            AnalysisScopeSelection.normalizedRect(
                from: CGPoint(x: -1, y: 0.25),
                to: CGPoint(x: 2, y: 0.75)
            )
        )
        #expect(clamped == CGRect(x: 0, y: 0.25, width: 1, height: 0.5))
    }

    @Test("collapsed and invalid selections are rejected")
    func invalidSelection() {
        #expect(
            AnalysisScopeSelection.normalizedRect(
                from: CGPoint(x: 0.5, y: 0.5),
                to: CGPoint(x: 0.5, y: 0.5)
            ) == nil
        )
        #expect(
            AnalysisScopeSelection.normalizedRect(
                from: CGPoint(x: CGFloat.infinity, y: 0),
                to: CGPoint(x: 1, y: 1)
            ) == nil
        )
    }

    @Test("normalized selection maps outward to top-left image pixels")
    func pixelMapping() {
        #expect(
            AnalysisScopeSelection.pixelRect(
                for: CGRect(x: 0.1, y: 0.2, width: 0.3, height: 0.4),
                imageWidth: 100,
                imageHeight: 50
            ) == CGRect(x: 10, y: 10, width: 30, height: 20)
        )
        #expect(
            AnalysisScopeSelection.pixelRect(
                for: CGRect(x: -0.2, y: 0.8, width: 0.5, height: 0.5),
                imageWidth: 100,
                imageHeight: 50
            ) == CGRect(x: 0, y: 40, width: 30, height: 10)
        )
    }

    @Test("cropped scope input has the selected pixel dimensions")
    func cropDimensions() throws {
        let colorSpace = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(
            CGContext(
                data: nil,
                width: 80,
                height: 60,
                bitsPerComponent: 8,
                bytesPerRow: 80 * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        )
        let source = try #require(context.makeImage())
        let crop = try #require(
            AnalysisScopeSelection.croppedImage(
                from: source,
                normalizedRect: CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5)
            )
        )
        #expect(crop.width == 40)
        #expect(crop.height == 30)
    }

    @Test("ScopeLabelsOverlay aligns Metal vertical margin to height and CPU margins to backing pixels")
    func scopeLabelsOverlayGeometryAlignment() {
        // Wide detached Metal scope (1440×500): verticalMargin must scale with height (16/720 * 500 = 11.11pt),
        // not width (32pt).
        let metalWide = ScopeLabelsOverlay.layoutMetrics(
            for: CGSize(width: 1440, height: 500),
            displayScale: 2.0,
            isMetal: true
        )
        #expect(abs(metalWide.verticalMargin - (16.0 / 720.0 * 500.0)) < 0.01)
        #expect(abs(metalWide.labelMargin - (68.0 / 720.0 * 1440.0)) < 0.01)

        // Narrow Retina CPU selection mini-scope (180×128 pt @ 2× -> 360×256 px):
        // CPU labelMargin is 34 px -> 17 pt (not clamped to 24 pt).
        let cpuMini = ScopeLabelsOverlay.layoutMetrics(
            for: CGSize(width: 180, height: 128),
            displayScale: 2.0,
            isMetal: false
        )
        #expect(abs(cpuMini.labelMargin - 17.0) < 0.5)
        #expect(abs(cpuMini.verticalMargin - 4.0) < 0.5)

        // Wide Retina CPU detached scope (1440×500 pt @ 2× -> clamped to 2048 px wide):
        // verticalMargin stays bounded by the clamped 2048 px render (45 px / 1000 px * 500 pt = 22.5 pt).
        let cpuWide = ScopeLabelsOverlay.layoutMetrics(
            for: CGSize(width: 1440, height: 500),
            displayScale: 2.0,
            isMetal: false
        )
        #expect(cpuWide.verticalMargin < 25.0)
    }
}
