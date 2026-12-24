import CoreGraphics
import CoreImage
import Metal
import simd
import Testing
@testable import Aagedal_Photo_Agent

@Suite("Scope render requests")
struct ScopeRenderRequestTests {
    @Test("presentation points become bounded backing pixels")
    func backingPixelSizing() throws {
        let ordinary = try #require(
            ScopeRenderRequest.outputPixelSize(
                for: CGSize(width: 320, height: 180),
                backingScale: 2
            )
        )
        #expect(ordinary == CGSize(width: 640, height: 360))

        let bounded = try #require(
            ScopeRenderRequest.outputPixelSize(
                for: CGSize(width: 4_000, height: 12),
                backingScale: 2
            )
        )
        #expect(
            bounded == CGSize(
                width: ScopeRenderRequest.maximumDimension,
                height: ScopeRenderRequest.minimumDimension
            )
        )
    }

    @Test("collapsed and invalid presentation geometry does not create a request")
    func invalidPresentationSizing() {
        #expect(
            ScopeRenderRequest.outputPixelSize(
                for: .zero,
                backingScale: 2
            ) == nil
        )
        #expect(
            ScopeRenderRequest.outputPixelSize(
                for: CGSize(width: 320, height: CGFloat.infinity),
                backingScale: 2
            ) == nil
        )
        #expect(
            ScopeRenderRequest.outputPixelSize(
                for: CGSize(width: 320, height: 180),
                backingScale: 0
            ) == nil
        )
    }

    @Test("presentation sizing preserves established scope shapes")
    func presentationShapes() {
        let available = CGSize(width: 700, height: 225)
        #expect(
            ScopePresentationSizing.contentSize(
                mode: .waveform,
                availableSize: available
            ) == available
        )
        #expect(
            ScopePresentationSizing.contentSize(
                mode: .vectorscope,
                availableSize: available
            ) == CGSize(width: 225, height: 225)
        )
        #expect(
            ScopePresentationSizing.contentSize(
                mode: .chromaticity,
                availableSize: available
            ) == CGSize(
                width: ScopePresentationSizing.chromaticityMaximumWidth,
                height: 225
            )
        )
    }

    @Test("unified renderer honors non-square output dimensions")
    func rendersRequestedDimensions() throws {
        let source = try makeSourceImage()
        let service = ScopeRenderService()

        let waveform = try #require(
            service.render(
                ScopeRenderRequest(
                    mode: .waveform,
                    outputSize: CGSize(width: 320, height: 180)
                ),
                from: source
            )
        )
        #expect(waveform.width == 320)
        #expect(waveform.height == 180)

        let vectorscope = try #require(
            service.render(
                ScopeRenderRequest(
                    mode: .vectorscope,
                    outputSize: CGSize(width: 200, height: 120)
                ),
                from: source
            )
        )
        #expect(vectorscope.width == 200)
        #expect(vectorscope.height == 120)
    }

    @Test("chromaticity scope safely decodes disk-cached PNG background without over-read")
    func chromaticityDiskCacheReloadsSafely() throws {
        let source = try makeSourceImage()
        let service = ScopeRenderService()
        let request = ScopeRenderRequest(
            mode: .chromaticity,
            outputSize: CGSize(width: 240, height: 240)
        )
        // First render computes and writes the PNG disk cache; second render exercises cache hit.
        let first = try #require(service.render(request, from: source))
        let second = try #require(service.render(request, from: source))
        #expect(first.width == 240 && first.height == 240)
        #expect(second.width == 240 && second.height == 240)
    }

    private func makeSourceImage() throws -> CGImage {
        let width = 16
        let height = 12
        let colorSpace = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(
            CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
        )
        let fillColor = try #require(
            CGColor(
                colorSpace: colorSpace,
                components: [0.2, 0.5, 0.8, 1]
            )
        )
        context.setFillColor(fillColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try #require(context.makeImage())
    }
}

@Suite("Metal GPU scope and Bradford white balance")
struct MetalScopeAndBradfordTests {
    @Test("BradfordWhiteBalance returns exact identity when target equals reference")
    func bradfordIdentityAtReference() {
        let matrix = BradfordWhiteBalance.matrix(
            temperature: 5600,
            tint: 12,
            reference: (temperature: 5600, tint: 12)
        )
        let identity = matrix_identity_float3x3
        for col in 0..<3 {
            for row in 0..<3 {
                #expect(abs(matrix[col][row] - identity[col][row]) < 1e-5)
            }
        }
    }

    @Test("BradfordWhiteBalance warms higher Kelvin, cools lower Kelvin, and stays finite at extremes")
    func bradfordDirectionAndBounds() {
        let warmer = BradfordWhiteBalance.matrix(
            temperature: 8500,
            tint: 0,
            reference: (temperature: 6500, tint: 0)
        )
        let warmGray = warmer * SIMD3<Float>(0.5, 0.5, 0.5)
        #expect(warmGray.x > warmGray.z, "Warming WB should boost red relative to blue, got \(warmGray)")

        let cooler = BradfordWhiteBalance.matrix(
            temperature: 3800,
            tint: 0,
            reference: (temperature: 6500, tint: 0)
        )
        let coolGray = cooler * SIMD3<Float>(0.5, 0.5, 0.5)
        #expect(coolGray.z > coolGray.x, "Cooling WB should boost blue relative to red, got \(coolGray)")

        for temp in [2000.0, 2500.0, 6500.0, 20000.0, 50000.0] {
            for tint in [-150.0, 0.0, 150.0] {
                let m = BradfordWhiteBalance.matrix(
                    temperature: temp,
                    tint: tint,
                    reference: (temperature: 6500, tint: 0)
                )
                for col in 0..<3 {
                    for row in 0..<3 {
                        #expect(m[col][row].isFinite)
                    }
                }
            }
        }
    }

    @Test("GPU waveform scope applies Brush mask alpha and global Anonymizer blackout")
    @MainActor
    func gpuScopeReflectsBrushMaskAndAnonymizer() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              let editPipeline = MetalLivePreviewPipeline(device: device, commandQueue: queue),
              let scopePipeline = MetalScopePipeline(device: device, commandQueue: queue)
        else { return }

        // Mid-grey source so exposure boost raises trace and blackout drops trace to bottom.
        let source = CIImage(color: CIColor(red: 0.25, green: 0.25, blue: 0.25, alpha: 1))
            .cropped(to: CGRect(x: 0, y: 0, width: 64, height: 64))
        editPipeline.uploadSourceImage(source)

        func renderScope(_ settings: CameraRawSettings, mode: ScopeViewModel.ScopeMode) throws -> [UInt8] {
            editPipeline.updateParams(settings)
            editPipeline.waitForCommittedGPUWork()
            let srcTex = try #require(editPipeline.sourceTexture)
            let paramsBuf = try #require(editPipeline.paramsBuffer)
            return try #require(
                scopePipeline.renderToPixels(
                    sourceTexture: srcTex,
                    editParamsBuffer: paramsBuf,
                    lutTexture: editPipeline.lutTexture,
                    colorLUTTexture: editPipeline.colorLUTTexture,
                    brushAlphaTexture: editPipeline.brushAlphaTexture,
                    maskBuffer: editPipeline.maskBuffer,
                    hslBuffer: editPipeline.hslBuffer,
                    orderBuffer: editPipeline.orderBuffer,
                    mode: mode
                )
            )
        }

        // 1. Baseline waveform
        let baseline = try renderScope(CameraRawSettings(), mode: .waveform)

        // 2. Full-coverage brush mask with +2.0 EV exposure boost
        var brushMask = MaskAdjustment(
            brush: BrushMaskGeometry(strokes: [
                BrushStroke(
                    dabs: [BrushDab(x: 0.5, y: 0.5, flow: 1.0, hardness: 1.0)],
                    radius: 1.5,
                    density: 1.0,
                    erase: false
                )
            ])
        )
        brushMask.exposure = 2.0
        var brushedSettings = CameraRawSettings()
        brushedSettings.localAdjustments = [brushMask]
        let brushed = try renderScope(brushedSettings, mode: .waveform)
        #expect(brushed != baseline, "GPU scope waveform must reflect active Brush mask edits")

        // 3. Global Anonymizer blackout
        var blackoutSettings = CameraRawSettings()
        blackoutSettings.anonymizer = AnonymizerSettings(amount: 100, blackOut: true)
        let blackout = try renderScope(blackoutSettings, mode: .waveform)
        #expect(blackout != baseline, "GPU scope waveform must reflect global Anonymizer blackout")

        // 4. Chromaticity cached background produces identical output across repeated renders
        let chromFirst = try renderScope(CameraRawSettings(), mode: .chromaticity)
        let chromSecond = try renderScope(CameraRawSettings(), mode: .chromaticity)
        #expect(chromFirst == chromSecond)
        #expect(chromFirst.contains { $0 > 0 })
    }

    @Test("Collapsing all Develop multi-scope cards does not trigger hidden single-scope CPU rendering")
    @MainActor
    func collapsedDevelopMultiScopesSkipSingleScopeFallback() throws {
        let vm = ScopeViewModel(scopeMode: .waveform, persistsScopeMode: false)
        vm.isMultiScopeLayoutActive = true
        vm.activeMultiScopeModes = []

        let colorSpace = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try #require(CGContext(
            data: nil,
            width: 8,
            height: 8,
            bitsPerComponent: 8,
            bytesPerRow: 32,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let img = try #require(ctx.makeImage())
        vm.updateImage(img)

        #expect(!vm.isComputing)
        #expect(vm.scopeImage == nil)
        #expect(vm.multiScopeImages.isEmpty)
    }

    @Test("updateParams(nil) clears HSL buffer so prior HSL edits do not leak onto unedited photos")
    @MainActor
    func updateParamsNilClearsHSLBuffer() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              let editPipeline = MetalLivePreviewPipeline(device: device, commandQueue: queue)
        else { return }

        let red = CIImage(color: CIColor(red: 0.8, green: 0.1, blue: 0.1, alpha: 1))
            .cropped(to: CGRect(x: 0, y: 0, width: 32, height: 32))
        editPipeline.uploadSourceImage(red)

        editPipeline.updateParams(nil)
        editPipeline.waitForCommittedGPUWork()
        let cleanBaseline = try #require(editPipeline.renderLiveSnapshotCGImage(
            crop: nil, exifOrientation: 1, maxLongEdge: 32, isHDR: false
        ))

        var hslSettings = CameraRawSettings()
        hslSettings.hslAdjustments = HSLAdjustments(red: HSLColorAdjustment(saturation: -100))
        editPipeline.updateParams(hslSettings)
        editPipeline.waitForCommittedGPUWork()
        let desaturated = try #require(editPipeline.renderLiveSnapshotCGImage(
            crop: nil, exifOrientation: 1, maxLongEdge: 32, isHDR: false
        ))

        editPipeline.updateParams(nil)
        editPipeline.waitForCommittedGPUWork()
        let afterReset = try #require(editPipeline.renderLiveSnapshotCGImage(
            crop: nil, exifOrientation: 1, maxLongEdge: 32, isHDR: false
        ))

        let baselineBytes = try #require(cleanBaseline.dataProvider?.data as Data?)
        let desatBytes = try #require(desaturated.dataProvider?.data as Data?)
        let resetBytes = try #require(afterReset.dataProvider?.data as Data?)
        #expect(desatBytes != baselineBytes)
        #expect(resetBytes == baselineBytes)
    }

    @Test("HSL preserves neutral HDR highlights above 1.0 instead of clamping them to 1.0")
    @MainActor
    func hslPreservesNeutralHDRHighlights() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              let editPipeline = MetalLivePreviewPipeline(device: device, commandQueue: queue)
        else { return }

        let hdrSpace = try #require(CGColorSpace(name: CGColorSpace.extendedLinearSRGB))
        let brightWhite = try #require(CIColor(red: 2.5, green: 2.5, blue: 2.5, alpha: 1.0, colorSpace: hdrSpace))
        let image = CIImage(color: brightWhite).cropped(to: CGRect(x: 0, y: 0, width: 16, height: 16))
        editPipeline.uploadSourceImage(image)

        var settings = CameraRawSettings()
        settings.hdrEditMode = 1
        settings.sourceHasHDRHeadroom = true
        settings.hslAdjustments = HSLAdjustments(red: HSLColorAdjustment(saturation: 30))
        editPipeline.updateParams(settings)
        editPipeline.waitForCommittedGPUWork()

        let rendered = try #require(editPipeline.renderLiveSnapshotCGImage(
            crop: nil, exifOrientation: 1, maxLongEdge: 16, isHDR: true
        ))
        let rawData = try #require(rendered.dataProvider?.data as Data?)
        let firstRed: Float = rawData.withUnsafeBytes { ptr in
            Float(ptr.bindMemory(to: Float16.self)[0])
        }
        #expect(firstRed > 2.0, "Neutral HDR highlight should remain above 2.0 (got \(firstRed))")
    }

    @Test("updateParams populates sourceSize from sourceTextureSize and preserves drawableSize and scale")
    @MainActor
    func updateParamsPreservesSizingMetadata() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              let editPipeline = MetalLivePreviewPipeline(device: device, commandQueue: queue)
        else { return }

        let source = CIImage(color: CIColor(red: 0.4, green: 0.5, blue: 0.6, alpha: 1))
            .cropped(to: CGRect(x: 0, y: 0, width: 64, height: 48))
        editPipeline.uploadSourceImage(source)

        let buffer = try #require(editPipeline.paramsBuffer)
        let ptr = buffer.contents().bindMemory(to: EditParams.self, capacity: 1)
        ptr.pointee.drawableSize = SIMD2<Float>(320, 240)
        ptr.pointee.scale = SIMD2<Float>(5, 5)

        editPipeline.updateParams(CameraRawSettings(clarity2012: 25))
        let afterNonNil = ptr.pointee
        #expect(afterNonNil.sourceSize == SIMD2<Float>(64, 48))
        #expect(afterNonNil.drawableSize == SIMD2<Float>(320, 240))
        #expect(afterNonNil.scale == SIMD2<Float>(5, 5))

        editPipeline.updateParams(nil)
        let afterNil = ptr.pointee
        #expect(afterNil.sourceSize == SIMD2<Float>(64, 48))
        #expect(afterNil.drawableSize == SIMD2<Float>(320, 240))
        #expect(afterNil.scale == SIMD2<Float>(5, 5))
    }

    @Test("renderLiveSnapshotCGImage strips active mask overlay so hover/selection tints never leak into Compare")
    @MainActor
    func liveSnapshotStripsMaskOverlay() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              let editPipeline = MetalLivePreviewPipeline(device: device, commandQueue: queue)
        else { return }

        let gray = CIImage(color: CIColor(red: 0.4, green: 0.4, blue: 0.4, alpha: 1))
            .cropped(to: CGRect(x: 0, y: 0, width: 32, height: 32))
        editPipeline.uploadSourceImage(gray)

        let mask = MaskAdjustment(
            name: "Subject",
            enabled: true,
            geometry: EllipseMaskGeometry(
                centerX: 0.5,
                centerY: 0.5,
                radiusX: 0.5,
                radiusY: 0.5,
                rotation: 0,
                feather: 0
            ),
            exposure: 0.0
        )
        var settings = CameraRawSettings()
        settings.localAdjustments = [mask]

        editPipeline.maskOverlayMaskID = nil
        editPipeline.maskMattePreviewMaskID = nil
        editPipeline.updateParams(settings)
        editPipeline.waitForCommittedGPUWork()
        let clean = try #require(editPipeline.renderLiveSnapshotCGImage(
            crop: nil, exifOrientation: 1, maxLongEdge: 32, isHDR: false
        ))

        editPipeline.maskMattePreviewMaskID = mask.id
        editPipeline.maskOverlayMaskID = mask.id
        editPipeline.updateParams(settings)
        editPipeline.waitForCommittedGPUWork()
        let buffer = try #require(editPipeline.paramsBuffer)
        let activeParams = buffer.contents().bindMemory(to: EditParams.self, capacity: 1).pointee
        #expect(activeParams.maskOverlayIndex == 0)
        #expect(activeParams.maskOverlayMode == 1)
        let withOverlayActive = try #require(editPipeline.renderLiveSnapshotCGImage(
            crop: nil, exifOrientation: 1, maxLongEdge: 32, isHDR: false
        ))

        let cleanBytes = try #require(clean.dataProvider?.data as Data?)
        let withOverlayBytes = try #require(withOverlayActive.dataProvider?.data as Data?)
        #expect(withOverlayBytes == cleanBytes)
    }

    @Test("FullScreenImageCache invalidates non-standardized URL aliases consistently")
    func fullScreenImageCacheInvalidatesStandardizedAliases() throws {
        let cache = FullScreenImageCache()
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fs-cache-norm-\(UUID().uuidString)", isDirectory: true)
        let standardURL = dir.appendingPathComponent("photo.jpg")
        let nonStandardURL = dir.appendingPathComponent("sub/..").appendingPathComponent("photo.jpg")
        let colorSpace = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let ctx = try #require(CGContext(
            data: nil, width: 8, height: 8, bitsPerComponent: 8, bytesPerRow: 32,
            space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        let image = try #require(ctx.makeImage())
        cache.store(image, for: nonStandardURL)
        #expect(cache.cachedImage(for: standardURL) != nil)
        cache.invalidateImage(for: standardURL)
        #expect(cache.cachedImage(for: nonStandardURL) == nil)
    }
}
