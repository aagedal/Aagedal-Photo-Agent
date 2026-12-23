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
}
