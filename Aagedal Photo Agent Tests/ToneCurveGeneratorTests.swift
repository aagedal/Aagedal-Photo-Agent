import Testing
import Foundation
import CoreImage
import Metal
@testable import Aagedal_Photo_Agent

/// Tests for tonal adjustment LUT generation and the separate final SDR output transform.
@Suite("ToneCurveGenerator")
struct ToneCurveGeneratorTests {

    /// Evaluates the LUT at a linear-light input value (linear interpolation).
    private func lutValue(_ lut: [Float], at x: Float) -> Float {
        let range = ToneCurveGenerator.domainMax - ToneCurveGenerator.domainMin
        let t = (x - ToneCurveGenerator.domainMin) / range
        let fIndex = t * Float(ToneCurveGenerator.lutSize - 1)
        let i0 = min(max(Int(fIndex), 0), ToneCurveGenerator.lutSize - 2)
        let frac = fIndex - Float(i0)
        return lut[i0] * (1.0 - frac) + lut[i0 + 1] * frac
    }

    private func settings(headroom: Bool, hdr: Bool = false, exposure: Double? = nil) -> CameraRawSettings {
        var s = CameraRawSettings()
        s.sourceHasHDRHeadroom = headroom ? true : nil
        s.hdrEditMode = hdr ? 1 : nil
        s.exposure2012 = exposure
        return s
    }

    @Test("No tonemap without headroom flag — super-whites pass through")
    func noTonemapWithoutFlag() {
        let lut = ToneCurveGenerator.generateLUT(settings: settings(headroom: false))
        #expect(abs(lutValue(lut, at: 0.5) - 0.5) < 0.01)
        #expect(abs(lutValue(lut, at: 1.5) - 1.5) < 0.01)
        #expect(abs(lutValue(lut, at: 3.0) - 3.0) < 0.01)
    }

    @Test("Adjustment LUT preserves scene headroom before the final output transform")
    func sdrTonemapShape() {
        let lut = ToneCurveGenerator.generateLUT(settings: settings(headroom: true))
        #expect(abs(lutValue(lut, at: 0.3) - 0.3) < 0.01)
        #expect(abs(lutValue(lut, at: 1.2) - 1.2) < 0.01)
        #expect(abs(lutValue(lut, at: 4.0) - 4.0) < 0.01)

        #expect(abs(ToneCurveGenerator.sdrOutputToneMap(0.69) - 0.69) < 0.01)
        let mid = ToneCurveGenerator.sdrOutputToneMap(1.2)
        #expect(mid > 0.9 && mid < 1.0)
        #expect(abs(ToneCurveGenerator.sdrOutputToneMap(1.6) - 1.0) < 0.005)
        #expect(abs(ToneCurveGenerator.sdrOutputToneMap(4.0) - 1.0) < 0.005)
        // Matches Apple's measured EDR=0 decode tonemap within its own scatter (~0.04)
        #expect(abs(ToneCurveGenerator.sdrOutputToneMap(0.825) - 0.811) < 0.04)
        #expect(abs(ToneCurveGenerator.sdrOutputToneMap(1.225) - 0.971) < 0.04)
    }

    @Test("SDR tonemap is monotone over the full domain")
    func sdrTonemapMonotone() {
        var previous = ToneCurveGenerator.sdrOutputToneMap(ToneCurveGenerator.domainMin)
        for i in 1..<ToneCurveGenerator.lutSize {
            let t = Float(i) / Float(ToneCurveGenerator.lutSize - 1)
            let x = ToneCurveGenerator.domainMin + t * (ToneCurveGenerator.domainMax - ToneCurveGenerator.domainMin)
            let value = ToneCurveGenerator.sdrOutputToneMap(x)
            #expect(value >= previous - 1e-5)
            previous = value
        }
    }

    @Test("HDR edit mode keeps headroom — no SDR tonemap")
    func hdrModeSkipsTonemap() {
        let lut = ToneCurveGenerator.generateLUT(settings: settings(headroom: true, hdr: true))
        #expect(abs(lutValue(lut, at: 3.0) - 3.0) < 0.01)
    }

    @Test("Negative exposure recovers distinct super-white detail in SDR")
    func negativeExposureRecoversHighlights() {
        let lut = ToneCurveGenerator.generateLUT(settings: settings(headroom: true, exposure: -1.5))
        // Two scene values that both rendered as flat white at 0 EV
        // (both >1.6) must now map to distinct values below SDR white.
        let a = ToneCurveGenerator.sdrOutputToneMap(lutValue(lut, at: 2.0))
        let b = ToneCurveGenerator.sdrOutputToneMap(lutValue(lut, at: 3.0))
        #expect(a < 1.0 && b < 1.0)
        #expect(b - a > 0.1)
        // And without the flag the same inputs would clip identically at encode:
        // both stay >1.0 with no rolloff.
        let noFlag = ToneCurveGenerator.generateLUT(settings: settings(headroom: false, exposure: -1.5))
        #expect(lutValue(noFlag, at: 3.0) > 1.0)
    }

    @Test("Output tonemapping is no longer represented as a global adjustment LUT")
    func identityAccountsForTonemap() {
        #expect(ToneCurveGenerator.isIdentity(settings: settings(headroom: true)) == true)
        #expect(ToneCurveGenerator.isIdentity(settings: settings(headroom: true, hdr: true)) == true)
        // No headroom, no edits: identity as before
        #expect(ToneCurveGenerator.isIdentity(settings: settings(headroom: false)) == true)
        #expect(ToneCurveGenerator.isIdentity(settings: nil) == true)
    }

    @Test("Two-point endpoint curves are active")
    func twoPointEndpointCurvesAreActive() {
        let identityCurve = ToneCurve(master: [
            ToneCurvePoint(x: 0, y: 0),
            ToneCurvePoint(x: 1, y: 1),
        ])
        #expect(identityCurve.isEmpty)

        var blackLift = CameraRawSettings()
        blackLift.toneCurve = ToneCurve(master: [
            ToneCurvePoint(x: 0, y: 0.2),
            ToneCurvePoint(x: 1, y: 1),
        ])
        #expect(blackLift.toneCurve?.isEmpty == false)
        let lifted = ToneCurveGenerator.generatePerChannelLUT(settings: blackLift).r
        #expect(lutValue(lifted, at: 0) > 0.02)

        var whitePull = CameraRawSettings()
        whitePull.toneCurve = ToneCurve(master: [
            ToneCurvePoint(x: 0, y: 0),
            ToneCurvePoint(x: 1, y: 0.8),
        ])
        #expect(whitePull.toneCurve?.isEmpty == false)
        let lowered = ToneCurveGenerator.generatePerChannelLUT(settings: whitePull).r
        #expect(lutValue(lowered, at: 1) < 0.8)
    }
}

/// Empirical check on the "loupe vs edit view disagree on color" caveat.
///
/// Both the edit view (`MetalEditPipeline.render(to:)`) and the loupe/grid path
/// (`CameraRawApproximation.apply` → `MetalEditPipeline.renderOffscreen`) drive the *same*
/// compute shader through the *same* `updateParams` LUT/WB/mask builder, so the per-pixel
/// color/contrast math is shared code. The only real variable between the two contexts is
/// source resolution: the edit view renders its full decode, while the loupe caches a
/// screen-resolution `renderOffscreen`. These tests render identical settings on identical
/// synthetic content at both resolutions through the real loupe entry point and measure the
/// resulting color delta in display (sRGB) code values — the "can you see it" number.
@Suite("Render pipeline parity (loupe vs edit-view resolution)")
struct RenderPipelineParityTests {
    private static let cs = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
    private static let ctx = CIContext(options: [
        .workingColorSpace: cs, .workingFormat: CIFormat.RGBAh, .cacheIntermediates: false,
    ])

    /// A smooth scene-referred gradient that ramps each channel from black up into the
    /// super-white (>1.0) range, so the SDR-tonemap shoulder and highlight rolloff are
    /// exercised, with a fixed warm chroma so white balance has something to act on.
    private func gradient(width: Int, height: Int) -> CIImage {
        var px = [Float](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let t = Float(x) / Float(width - 1)
                let v = t * 1.6                       // 0 … 1.6 (into super-white)
                let i = (y * width + x) * 4
                px[i + 0] = v * 1.00
                px[i + 1] = v * 0.82
                px[i + 2] = v * 0.64
                px[i + 3] = 1
            }
        }
        let data = Data(bytes: px, count: px.count * MemoryLayout<Float>.size)
        return CIImage(bitmapData: data, bytesPerRow: width * 4 * MemoryLayout<Float>.size,
                       size: CGSize(width: width, height: height), format: .RGBAf, colorSpace: Self.cs)
    }

    /// A representative develop edit: exposure/contrast/tone moves, saturation+vibrance, and a
    /// white-balance shift — strong enough to make any pipeline discrepancy visible.
    private func representativeSettings() -> CameraRawSettings {
        var s = CameraRawSettings()
        s.sourceHasHDRHeadroom = true        // RAW-like → engages the SDR tonemap shoulder
        s.exposure2012 = 0.3
        s.contrast2012 = 25
        s.highlights2012 = -40
        s.shadows2012 = 35
        s.whites2012 = 15
        s.blacks2012 = -12
        s.saturation = 20
        s.vibrance = 15
        s.sharpness = 50
        s.clarity2012 = 24
        s.dehaze = 19
        s.temperature = 5200
        s.asShotNeutralTemperature = 5500
        s.tint = 8
        s.asShotNeutralTint = 0
        s.hasSettings = true
        return s
    }

    /// Renders `image` to a float bitmap and samples `count` interior columns at mid-height,
    /// keyed by normalized x so the two resolutions are compared at the same scene position.
    private func sampleRow(_ image: CIImage, count: Int) -> [SIMD3<Float>] {
        let ext = image.extent
        let w = Int(ext.width), h = Int(ext.height)
        var buf = [Float](repeating: 0, count: w * h * 4)
        Self.ctx.render(image, toBitmap: &buf, rowBytes: w * 4 * MemoryLayout<Float>.size,
                        bounds: ext, format: .RGBAf, colorSpace: Self.cs)
        let y = h / 2
        var out: [SIMD3<Float>] = []
        out.reserveCapacity(count)
        for k in 0..<count {
            // Interior only (skip the outer 8%) so edge resampling doesn't dominate the metric.
            let nx = 0.08 + 0.84 * (Float(k) + 0.5) / Float(count)
            let x = min(max(Int(nx * Float(w)), 0), w - 1)
            let i = (y * w + x) * 4
            out.append(SIMD3(buf[i], buf[i + 1], buf[i + 2]))
        }
        return out
    }

    private func toSRGBCode(_ v: Float) -> Float {
        let c = min(max(v, 0), 1)
        let enc = c <= 0.0031308 ? c * 12.92 : 1.055 * pow(c, 1 / 2.4) - 0.055
        return enc * 255
    }

    @Test("Loupe-res and edit-res renders agree within display rounding")
    func resolutionParity() {
        let settings = representativeSettings()

        // Edit-view-like: render the full-resolution decode.
        let full = gradient(width: 1600, height: 200)
        // Loupe-like: a screen-resolution downsample of the same scene.
        let small = gradient(width: 640, height: 80)

        let fullOut = CameraRawApproximation.applyWithCrop(to: full, settings: settings)
        let smallOut = CameraRawApproximation.applyWithCrop(to: small, settings: settings)

        // Sanity: the edit actually changed the pixels (i.e. Metal render ran, not a pass-through).
        let srcSample = sampleRow(full, count: 32)
        let fullSample = sampleRow(fullOut, count: 32)
        let changed = zip(srcSample, fullSample).contains { abs(($0 - $1).max()) > 0.02 }
        #expect(changed, "render produced no change — Metal pipeline likely unavailable; parity result not meaningful")

        let a = sampleRow(fullOut, count: 64)
        let b = sampleRow(smallOut, count: 64)

        var maxCode: Float = 0
        var sumCode: Float = 0
        var n = 0
        for (pa, pb) in zip(a, b) {
            for ch in 0..<3 {
                let d = abs(toSRGBCode(pa[ch]) - toSRGBCode(pb[ch]))
                maxCode = max(maxCode, d)
                sumCode += d
                n += 1
            }
        }
        let meanCode = sumCode / Float(n)
        print(String(format: "[parity] loupe-res vs edit-res: mean ΔsRGB = %.3f code values, max ΔsRGB = %.3f code values (0–255)", meanCode, maxCode))

        // A difference under ~2 code values out of 255 is below the perceptual threshold for a
        // smooth gradient and within display-rounding noise — i.e. "good enough", no visible pop.
        #expect(meanCode < 2.0)
        #expect(maxCode < 4.0)
    }

    @Test("Re-rendering identical settings is deterministic (shared pipeline)")
    func determinism() {
        let settings = representativeSettings()
        let img = gradient(width: 800, height: 100)
        let first = sampleRow(CameraRawApproximation.applyWithCrop(to: img, settings: settings), count: 64)
        let second = sampleRow(CameraRawApproximation.applyWithCrop(to: img, settings: settings), count: 64)
        var maxCode: Float = 0
        for (pa, pb) in zip(first, second) {
            for ch in 0..<3 {
                maxCode = max(maxCode, abs(toSRGBCode(pa[ch]) - toSRGBCode(pb[ch])))
            }
        }
        print(String(format: "[parity] determinism: max ΔsRGB across two identical renders = %.4f code values", maxCode))
        #expect(maxCode < 0.5)
    }
}

@Suite("Global detail adjustments")
struct GlobalDetailAdjustmentTests {
    private static let cs = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
    private static let ctx = CIContext(options: [.workingColorSpace: cs, .workingFormat: CIFormat.RGBAf])

    private func verticalStep(
        size: Int = 64,
        splitX: Int? = nil,
        low: Float = 0.25,
        high: Float = 0.75
    ) -> CIImage {
        let edge = splitX ?? size / 2
        var pixels = [Float](repeating: 0, count: size * size * 4)
        for y in 0..<size {
            for x in 0..<size {
                let value = x < edge ? low : high
                let index = (y * size + x) * 4
                pixels[index] = value
                pixels[index + 1] = value
                pixels[index + 2] = value
                pixels[index + 3] = 1
            }
        }
        let data = Data(bytes: pixels, count: pixels.count * MemoryLayout<Float>.size)
        return CIImage(
            bitmapData: data,
            bytesPerRow: size * 4 * MemoryLayout<Float>.size,
            size: CGSize(width: size, height: size),
            format: .RGBAf,
            colorSpace: Self.cs
        )
    }

    private func sample(_ image: CIImage, x: Int, y: Int) -> Float {
        var pixel = [Float](repeating: 0, count: 4)
        Self.ctx.render(
            image,
            toBitmap: &pixel,
            rowBytes: 4 * MemoryLayout<Float>.size,
            bounds: CGRect(x: image.extent.minX + CGFloat(x), y: image.extent.minY + CGFloat(y), width: 1, height: 1),
            format: .RGBAf,
            colorSpace: Self.cs
        )
        return pixel[0]
    }

    @Test("Sharpness increases fine edge contrast")
    func sharpnessIncreasesEdgeContrast() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { return }
        let source = verticalStep()
        var settings = CameraRawSettings()
        settings.sharpness = 150
        var baselineSettings = CameraRawSettings()
        baselineSettings.sharpness = 1
        let result = try #require(MetalEditPipeline.renderOffscreen(source: source, settings: settings))
        let baseline = try #require(MetalEditPipeline.renderOffscreen(source: source, settings: baselineSettings))
        let edgeContrast = sample(result, x: 32, y: 32) - sample(result, x: 31, y: 32)
        let baselineContrast = sample(baseline, x: 32, y: 32) - sample(baseline, x: 31, y: 32)
        #expect(edgeContrast > baselineContrast + 0.05)
    }

    @Test("Sharpness remains visible when a high-resolution image is fitted to the preview")
    func sharpnessUsesPreviewPixelFootprint() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { return }
        // Put the edge between two preview samples. A fixed one-source-pixel kernel cannot
        // reach it from either sample after this 8:1 reduction, so its effect disappears.
        let source = verticalStep(size: 512, splitX: 260)
        var settings = CameraRawSettings()
        settings.sharpness = 150
        var baselineSettings = CameraRawSettings()
        baselineSettings.sharpness = 1
        let previewSize = CGSize(width: 64, height: 64)
        let result = try #require(MetalEditPipeline.renderOffscreen(
            source: source, settings: settings, outputSize: previewSize
        ))
        let baseline = try #require(MetalEditPipeline.renderOffscreen(
            source: source, settings: baselineSettings, outputSize: previewSize
        ))
        let edgeContrast = sample(result, x: 33, y: 32) - sample(result, x: 32, y: 32)
        let baselineContrast = sample(baseline, x: 33, y: 32) - sample(baseline, x: 32, y: 32)
        #expect(edgeContrast > baselineContrast + 0.05)
    }

    @Test("Sharpness enhances subtle texture at a typical slider value")
    func sharpnessEnhancesSubtleTexture() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { return }
        let source = verticalStep(low: 0.48, high: 0.52)
        var settings = CameraRawSettings()
        settings.sharpness = 50
        var baselineSettings = CameraRawSettings()
        baselineSettings.sharpness = 1
        let result = try #require(MetalEditPipeline.renderOffscreen(source: source, settings: settings))
        let baseline = try #require(MetalEditPipeline.renderOffscreen(source: source, settings: baselineSettings))
        let edgeContrast = sample(result, x: 32, y: 32) - sample(result, x: 31, y: 32)
        let baselineContrast = sample(baseline, x: 32, y: 32) - sample(baseline, x: 31, y: 32)
        #expect(edgeContrast > baselineContrast * 1.15)
    }

    @Test("Positive clarity increases medium-scale edge contrast")
    func clarityIncreasesLocalContrast() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { return }
        let source = verticalStep()
        var settings = CameraRawSettings()
        settings.clarity2012 = 100
        let result = try #require(MetalEditPipeline.renderOffscreen(source: source, settings: settings))
        let edgeContrast = sample(result, x: 34, y: 32) - sample(result, x: 29, y: 32)
        #expect(edgeContrast > 0.5)
    }

    @Test("Dehaze removes or adds a neutral veil according to sign")
    func dehazeDirection() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { return }
        let source = CIImage(color: CIColor(red: 0.55, green: 0.55, blue: 0.55, colorSpace: Self.cs)!)
            .cropped(to: CGRect(x: 0, y: 0, width: 32, height: 32))
        var positive = CameraRawSettings()
        positive.dehaze = 100
        var negative = CameraRawSettings()
        negative.dehaze = -100
        let clearer = try #require(MetalEditPipeline.renderOffscreen(source: source, settings: positive))
        let hazier = try #require(MetalEditPipeline.renderOffscreen(source: source, settings: negative))
        #expect(sample(clearer, x: 16, y: 16) < 0.45)
        #expect(sample(hazier, x: 16, y: 16) > 0.65)
    }

    @Test("Explicit zero ACR tonal sliders and identity curves count as identity")
    func explicitZeroSlidersAreIdentity() {
        var zeros = CameraRawSettings()
        zeros.exposure2012 = 0
        zeros.contrast2012 = 0
        zeros.highlights2012 = 0
        zeros.shadows2012 = 0
        zeros.whites2012 = 0
        zeros.blacks2012 = 0
        zeros.toneCurve = ToneCurve(master: [
            ToneCurvePoint(x: 0, y: 0),
            ToneCurvePoint(x: 1, y: 1),
        ])
        #expect(ToneCurveGenerator.isIdentity(settings: zeros))
        #expect(MetalEditPipeline.isIdentitySettings(zeros))
    }

    @Test("Offscreen Metal singleton resets as-shot WB reference between photos")
    func offscreenSingletonResetsAsShotWB() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { return }
        let gray = CIImage(color: CIColor(red: 0.4, green: 0.4, blue: 0.4, colorSpace: Self.cs)!)
            .cropped(to: CGRect(x: 0, y: 0, width: 16, height: 16))

        var rawSettings = CameraRawSettings()
        rawSettings.asShotNeutralTemperature = 3200
        rawSettings.asShotNeutralTint = 15
        rawSettings.whiteBalance = "Custom"
        rawSettings.temperature = 6500
        rawSettings.tint = 0
        _ = try #require(MetalEditPipeline.renderOffscreen(source: gray, settings: rawSettings))

        // Follow with a non-RAW photo (no asShotNeutralTemperature/Tint) using Custom 6500K / 0 tint:
        // must remain neutral rather than inheriting the prior RAW's 3200K reference.
        var jpegSettings = CameraRawSettings()
        jpegSettings.whiteBalance = "Custom"
        jpegSettings.temperature = 6500
        jpegSettings.tint = 0
        let rendered = try #require(MetalEditPipeline.renderOffscreen(source: gray, settings: jpegSettings))
        let cg = try #require(CameraRawApproximation.ciContext.createCGImage(
            rendered, from: CGRect(x: 8, y: 8, width: 1, height: 1),
            format: .RGBAf, colorSpace: Self.cs
        ))
        var rgba = [Float](repeating: 0, count: 4)
        let ctx = try #require(CGContext(
            data: &rgba, width: 1, height: 1, bitsPerComponent: 32, bytesPerRow: 16,
            space: Self.cs,
            bitmapInfo: CGBitmapInfo.floatComponents.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        #expect(abs(rgba[0] - rgba[2]) < 0.02)
    }

    @Test("Offscreen cropped Metal render transforms sensor-frame crop for rotated photos")
    func offscreenCroppedTransformsOrientation() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { return }
        // Display-oriented portrait image (20 wide × 40 tall) originating from a 90° CW rotated sensor (orientation 6).
        // Red on the top half (display y in [20, 40] in CoreImage coords), blue on the bottom half.
        let topRed = CIImage(color: CIColor(red: 0.8, green: 0.1, blue: 0.1, colorSpace: Self.cs)!)
            .cropped(to: CGRect(x: 0, y: 20, width: 20, height: 20))
        let bottomBlue = CIImage(color: CIColor(red: 0.1, green: 0.1, blue: 0.8, colorSpace: Self.cs)!)
            .cropped(to: CGRect(x: 0, y: 0, width: 20, height: 20))
        let portrait = topRed.composited(over: bottomBlue)

        // Crop the top half in display space (left=0, right=1, top=0, bottom=0.5), stored in sensor frame for orientation 6.
        let displayCrop = CameraRawCrop(top: 0.0, left: 0.0, bottom: 0.5, right: 1.0, angle: 0, hasCrop: true)
        let sensorCrop = displayCrop.transformedForSensor(orientation: 6)
        var settings = CameraRawSettings()
        settings.crop = sensorCrop

        let cropped = try #require(MetalEditPipeline.renderOffscreenCropped(
            source: portrait, settings: settings, exifOrientation: 6
        ))
        #expect(Int(cropped.extent.width.rounded()) == 20)
        #expect(Int(cropped.extent.height.rounded()) == 20)
        let cg = try #require(CameraRawApproximation.ciContext.createCGImage(
            cropped, from: CGRect(x: 10, y: 10, width: 1, height: 1),
            format: .RGBAf, colorSpace: Self.cs
        ))
        var rgba = [Float](repeating: 0, count: 4)
        let ctx = try #require(CGContext(
            data: &rgba, width: 1, height: 1, bitsPerComponent: 32, bytesPerRow: 16,
            space: Self.cs,
            bitmapInfo: CGBitmapInfo.floatComponents.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        #expect(rgba[0] > 0.6 && rgba[2] < 0.25)
    }
}
