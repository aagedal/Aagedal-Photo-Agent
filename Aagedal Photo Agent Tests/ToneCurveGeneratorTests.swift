import Testing
import Foundation
import CoreImage
import Metal
import SwiftMediaMetadata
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
        settings.exposure2012 = 0.01
        settings.crop = sensorCrop

        let cropped = try #require(MetalEditPipeline.renderOffscreenCropped(
            source: portrait, settings: settings, exifOrientation: 6
        ))
        #expect(Int(cropped.extent.width.rounded()) == 20)
        #expect(Int(cropped.extent.height.rounded()) == 20)
        var rgba = [Float](repeating: 0, count: 4)
        Self.ctx.render(
            cropped,
            toBitmap: &rgba,
            rowBytes: 4 * MemoryLayout<Float>.size,
            bounds: CGRect(x: cropped.extent.minX + 10, y: cropped.extent.minY + 10, width: 1, height: 1),
            format: .RGBAf,
            colorSpace: Self.cs
        )
        #expect(rgba[0] > 0.6 && rgba[2] < 0.25, "expected red top half, got rgba=\(rgba)")
    }
}

@Suite("Mask Enhancements & Highlight Headroom")
struct MaskEnhancementsTests {
    private static let cs = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
    private static let ctx = CIContext(options: [.workingColorSpace: cs, .workingFormat: CIFormat.RGBAf])

    private func makeImage(width: Int, height: Int, pixel: (Int, Int) -> SIMD3<Float>) -> CIImage {
        var data = [Float](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let c = pixel(x, y)
                let i = (y * width + x) * 4
                data[i] = c.x
                data[i + 1] = c.y
                data[i + 2] = c.z
                data[i + 3] = 1
            }
        }
        return CIImage(
            bitmapData: Data(bytes: data, count: data.count * MemoryLayout<Float>.size),
            bytesPerRow: width * 4 * MemoryLayout<Float>.size,
            size: CGSize(width: width, height: height),
            format: .RGBAf,
            colorSpace: Self.cs
        )
    }

    private func sampleRGB(_ image: CIImage, x: Int, y: Int) -> SIMD3<Float> {
        var px = [Float](repeating: 0, count: 4)
        Self.ctx.render(
            image,
            toBitmap: &px,
            rowBytes: 4 * MemoryLayout<Float>.size,
            bounds: CGRect(
                x: image.extent.minX + CGFloat(x),
                y: image.extent.minY + CGFloat(y),
                width: 1,
                height: 1
            ),
            format: .RGBAf,
            colorSpace: Self.cs
        )
        return SIMD3(px[0], px[1], px[2])
    }

    @Test("MaskParams and EditParams Swift/Metal layout lockstep")
    func structLayoutLockstep() {
        #expect(MemoryLayout<MaskParams>.stride == 120)
        #expect(MemoryLayout<EditParams>.stride == 256)
        #expect(DevelopLayerLimits.maxEnabledMasks == 16)
    }

    @Test("Downstream local mask preserves moon highlight contrast after +4 EV global boost")
    func downstreamLocalMaskRecoversGlobalExposureHeadroom() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { return }
        // Left half: moon dark crater (0.25) vs bright crater rim (0.65); right half: dark sky (0.02).
        let source = makeImage(width: 64, height: 32) { x, y in
            if x < 32 {
                let v: Float = y < 16 ? 0.25 : 0.65
                return SIMD3(repeating: v)
            }
            return SIMD3(repeating: 0.02)
        }

        var settings = CameraRawSettings()
        settings.exposure2012 = 4.0
        var moonMask = MaskAdjustment(name: "Moon", linearGradient: LinearGradientMaskGeometry(
            startX: 0.45, startY: 0.5, endX: 0.55, endY: 0.5
        ))
        moonMask.exposure = -4.0
        settings.localAdjustments = [moonMask]

        let rendered = try #require(MetalEditPipeline.renderOffscreen(source: source, settings: settings))
        // CoreImage origin is bottom-left, Metal top-left; sample both halves of the moon (x = 8).
        let a = sampleRGB(rendered, x: 8, y: 8).x
        let b = sampleRGB(rendered, x: 8, y: 24).x
        let moonLow = min(a, b)
        let moonHigh = max(a, b)
        let sky = sampleRGB(rendered, x: 56, y: 16).x

        // Before our fix, global +4 EV squashed [0.25, 0.65] into ~[1.01, 1.05], so -4 EV produced
        // a flat ~0.064 gray blob (contrast < 0.01). With deferred highlight rolloff, full contrast survives!
        #expect(abs(moonLow - 0.25) < 0.05)
        #expect(moonHigh - moonLow > 0.30)
        #expect(sky > 0.25)
    }

    @Test("SDR custom tone curve preserves super-white headroom proportionally")
    func sdrToneCurvePreservesHeadroom() {
        var settings = CameraRawSettings()
        settings.exposure2012 = 3.0
        settings.toneCurve = ToneCurve(master: [
            ToneCurvePoint(x: 0, y: 0),
            ToneCurvePoint(x: 0.5, y: 0.55),
            ToneCurvePoint(x: 1, y: 1),
        ])
        let (rLUT, _, _) = ToneCurveGenerator.generatePerChannelLUT(settings: settings)
        let range = ToneCurveGenerator.domainMax - ToneCurveGenerator.domainMin
        func eval(_ x: Float) -> Float {
            let t = (x - ToneCurveGenerator.domainMin) / range
            let idx = min(max(Int((t * Float(ToneCurveGenerator.lutSize - 1)).rounded()), 0), ToneCurveGenerator.lutSize - 1)
            return rLUT[idx]
        }
        // 0.5 * 8 = 4.0 and 1.0 * 8 = 8.0 must remain distinct above 1.0, not clipped flat at 1.0.
        #expect(eval(1.0) > eval(0.5) + 3.0)
    }

    @Test("Linear gradient mask renders smooth transition and round-trips through XMP")
    func linearGradientRenderAndXMP() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { return }
        let source = makeImage(width: 64, height: 64) { _, _ in SIMD3(repeating: 0.25) }
        var mask = MaskAdjustment(
            name: "Sky Gradient",
            linearGradient: LinearGradientMaskGeometry(startX: 0.5, startY: 0.2, endX: 0.5, endY: 0.8),
            exposure: 2.0
        )
        mask.dehaze = 35
        var settings = CameraRawSettings()
        settings.localAdjustments = [mask]

        let rendered = try #require(MetalEditPipeline.renderOffscreen(source: source, settings: settings))
        // CoreImage y=60 is top of image (display y≈0.06, full coverage); y=4 is bottom (zero coverage).
        let top = sampleRGB(rendered, x: 32, y: 60).x
        let bottom = sampleRGB(rendered, x: 32, y: 4).x
        #expect(top > bottom + 0.5)

        // Round-trip through XMPDataBuilder + parseMaskGroupBasedCorrections
        var xmp = XMPData()
        XMPDataBuilder.applyMasks([mask], preserved: [], into: &xmp)
        let raw = xmp.value(namespace: XMPNamespace.crs, property: "MaskGroupBasedCorrections")
        #expect(raw != nil)
        let encoded = encodeMaskGroupBasedCorrections([mask])
        #expect(encoded.count == 1)
        #expect(encoded[0].maskFields.contains { $0.name == "What" && $0.value == "Mask/Gradient" })
        #expect(encoded[0].correctionFields.contains { $0.name == "LocalDehaze" && $0.value == "0.35" })
    }

    @Test("Luminance range gating restricts mask to bright pixels only")
    func luminanceRangeGating() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { return }
        let source = makeImage(width: 64, height: 32) { x, _ in
            x < 32 ? SIMD3(repeating: 0.05) : SIMD3(repeating: 0.70)
        }
        var mask = MaskAdjustment(name: "Highlights Only", fullFrame: true, exposure: -2.0)
        mask.luminanceRange = LuminanceRangeMask(minLuminance: 0.65, maxLuminance: 1.0, featherLow: 0.05, featherHigh: 0.05)
        var settings = CameraRawSettings()
        settings.localAdjustments = [mask]

        let rendered = try #require(MetalEditPipeline.renderOffscreen(source: source, settings: settings))
        let shadowPixel = sampleRGB(rendered, x: 8, y: 16).x
        let brightPixel = sampleRGB(rendered, x: 56, y: 16).x
        // Shadow stays ~0.05; bright pixel drops by ~-2 EV (0.70 → ~0.175).
        #expect(abs(shadowPixel - 0.05) < 0.015)
        #expect(brightPixel < 0.25)
    }

    @Test("Resolve-style linked mask inherits source shape with independent invert and survives source deletion")
    func linkedMaskInheritanceAndDeletionSafety() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { return }
        let source = makeImage(width: 64, height: 32) { _, _ in SIMD3(repeating: 0.25) }

        let primary = MaskAdjustment(
            name: "Left Half",
            linearGradient: LinearGradientMaskGeometry(startX: 0.48, startY: 0.5, endX: 0.52, endY: 0.5),
            exposure: 1.0
        )
        let linked = MaskAdjustment(
            name: "Right Half",
            inverted: true,
            linkedMaskID: primary.id,
            exposure: -1.0
        )
        var settings = CameraRawSettings()
        settings.localAdjustments = [primary, linked]

        let rendered = try #require(MetalEditPipeline.renderOffscreen(source: source, settings: settings))
        let left = sampleRGB(rendered, x: 8, y: 16).x
        let right = sampleRGB(rendered, x: 56, y: 16).x
        #expect(left > 0.42)   // 0.25 * 2 = 0.50
        #expect(right < 0.18)  // 0.25 * 0.5 = 0.125

        // Deleting the primary mask snapshots its shape onto the linked mask so it never breaks.
        let session = DevelopLayerSessionCoordinator()
        session.selectedLayer = .mask(primary.id)
        _ = session.deleteSelectedLayer(in: &settings)
        #expect(settings.localAdjustments?.count == 1)
        #expect(settings.localAdjustments?[0].linkedMaskID == nil)
        #expect(settings.localAdjustments?[0].linearGradient == primary.linearGradient)
    }

    @Test("Wide-gamut negative channels are preserved through local Blacks and Shadows")
    func wideGamutLocalBlacksPreservesNegativeChannels() throws {
        guard MTLCreateSystemDefaultDevice() != nil,
              let p3 = CGColorSpace(name: CGColorSpace.linearDisplayP3) else { return }
        // Pure saturated Display P3 red maps to (~1.225, ~-0.042, ~-0.020) in extended linear sRGB,
        // and pure Display P3 green maps to (~-0.225, ~1.042, ~-0.079).
        let source = CIImage(color: CIColor(red: 0.0, green: 1.0, blue: 0.0, colorSpace: p3)!)
            .cropped(to: CGRect(x: 0, y: 0, width: 16, height: 16))
        var mask = MaskAdjustment(name: "Wide Gamut", fullFrame: true)
        mask.blacks = 50
        mask.shadows = 50
        var settings = CameraRawSettings()
        settings.localAdjustments = [mask]

        let rendered = try #require(MetalEditPipeline.renderOffscreen(source: source, settings: settings))
        let px = sampleRGB(rendered, x: 8, y: 8)
        #expect(px.x < -0.15, "negative wide-gamut red channel should not be clamped to 0, got \(px)")
    }

    @Test("Live brush stroke matches authoritative rebuild for flow < 1 overlapping strokes")
    @MainActor
    func liveBrushStrokeParityWithRebuild() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              let pipeline = MetalLivePreviewPipeline(device: device, commandQueue: queue) else { return }
        let size = MTLSize(width: 64, height: 64, depth: 1)
        let stroke1 = BrushStroke(dabs: [BrushDab(x: 0.5, y: 0.5, flow: 0.5, hardness: 1.0)], radius: 0.25, density: 1.0, erase: false)
        let stroke2 = BrushStroke(dabs: [BrushDab(x: 0.5, y: 0.5, flow: 0.5, hardness: 1.0)], radius: 0.25, density: 1.0, erase: false)

        // Build slice with stroke1, then live-stamp stroke2 via beginLiveBrushStroke.
        _ = pipeline.rebuildMaskAlpha([.brush(BrushMaskGeometry(strokes: [stroke1]))], size: size)
        #expect(pipeline.beginLiveBrushStroke(layer: 0))
        #expect(pipeline.stampBrushStroke(stroke2, layer: 0))
        pipeline.endLiveBrushStroke()
        pipeline.waitForCommittedGPUWork()

        var liveHalf: UInt16 = 0
        pipeline.brushAlphaTexture?.getBytes(
            &liveHalf, bytesPerRow: 2, bytesPerImage: 2,
            from: MTLRegionMake2D(32, 32, 1, 1), mipmapLevel: 0, slice: 0
        )
        let liveVal = Float(Float16(bitPattern: liveHalf))

        // Authoritative rebuild with [stroke1, stroke2]: 0.5 + 0.5*(1 - 0.5) = 0.75.
        _ = pipeline.rebuildMaskAlpha([.brush(BrushMaskGeometry(strokes: [stroke1, stroke2]))], size: size)
        var rebuildHalf: UInt16 = 0
        pipeline.brushAlphaTexture?.getBytes(
            &rebuildHalf, bytesPerRow: 2, bytesPerImage: 2,
            from: MTLRegionMake2D(32, 32, 1, 1), mipmapLevel: 0, slice: 0
        )
        let rebuildVal = Float(Float16(bitPattern: rebuildHalf))

        #expect(abs(liveVal - 0.75) < 0.02)
        #expect(abs(liveVal - rebuildVal) < 0.005)
    }
}

@Suite("RAW Highlight Reconstruction & Per-Image Decode Profile")
struct RAWHighlightRecoveryTests {
    private static let cs = CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!
    private static let ctx = CIContext(options: [.workingColorSpace: cs, .workingFormat: CIFormat.RGBAf])

    private func makeImage(width: Int, height: Int, pixel: (Int, Int) -> SIMD3<Float>) -> CIImage {
        var data = [Float](repeating: 0, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let c = pixel(x, y)
                let i = (y * width + x) * 4
                data[i] = c.x
                data[i + 1] = c.y
                data[i + 2] = c.z
                data[i + 3] = 1
            }
        }
        return CIImage(
            bitmapData: Data(bytes: data, count: data.count * MemoryLayout<Float>.size),
            bytesPerRow: width * 4 * MemoryLayout<Float>.size,
            size: CGSize(width: width, height: height),
            format: .RGBAf,
            colorSpace: Self.cs
        )
    }

    private func sampleRGB(_ image: CIImage, x: Int, y: Int) -> SIMD3<Float> {
        var px = [Float](repeating: 0, count: 4)
        Self.ctx.render(
            image,
            toBitmap: &px,
            rowBytes: 4 * MemoryLayout<Float>.size,
            bounds: CGRect(
                x: image.extent.minX + CGFloat(x),
                y: image.extent.minY + CGFloat(y),
                width: 1,
                height: 1
            ),
            format: .RGBAf,
            colorSpace: Self.cs
        )
        return SIMD3(px[0], px[1], px[2])
    }

    @Test("Highlight reconstruction suppresses magenta clipping casts while leaving midtones untouched")
    func suppressesMagentaClipAndPreservesMidtones() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { return }
        // 3 vertical bands:
        // x in 0..<16: saturated midtone (0.55, 0.20, 0.10) — maxC <= 0.78, must be untouched
        // x in 16..<32: magenta-clipped highlight (1.30, 0.75, 1.30)
        // x in 32..<48: brighter magenta-clipped highlight (1.30, 0.95, 1.30)
        let source = makeImage(width: 48, height: 16) { x, _ in
            if x < 16 { return SIMD3(0.55, 0.20, 0.10) }
            if x < 32 { return SIMD3(1.30, 0.75, 1.30) }
            return SIMD3(1.30, 0.95, 1.30)
        }

        var baselineSettings = CameraRawSettings()
        baselineSettings.exposure2012 = -1.5
        baselineSettings.sourceHasHDRHeadroom = true

        var recoveredSettings = baselineSettings
        recoveredSettings.highlightReconstruction = 100

        let baseline = try #require(MetalEditPipeline.renderOffscreen(source: source, settings: baselineSettings))
        let recovered = try #require(MetalEditPipeline.renderOffscreen(source: source, settings: recoveredSettings))

        // Midtones must remain identical (zero color shift).
        let midBase = sampleRGB(baseline, x: 8, y: 8)
        let midRec = sampleRGB(recovered, x: 8, y: 8)
        #expect(abs(midRec.x - midBase.x) < 0.002)
        #expect(abs(midRec.y - midBase.y) < 0.002)
        #expect(abs(midRec.z - midBase.z) < 0.002)

        // Baseline magenta highlight has strong R/B excess over G; reconstructed becomes neutral.
        let magBase = sampleRGB(baseline, x: 24, y: 8)
        let magRec = sampleRGB(recovered, x: 24, y: 8)
        #expect(magBase.x - magBase.y > 0.15)
        #expect(abs(magRec.x - magRec.y) < 0.02, "expected neutral reconstructed highlight, got \(magRec)")
        #expect(abs(magRec.z - magRec.y) < 0.02, "expected neutral reconstructed highlight, got \(magRec)")

        // Brighter surviving green channel stays monotonically brighter after reconstruction.
        let brighterRec = sampleRGB(recovered, x: 40, y: 8)
        #expect(brighterRec.y > magRec.y + 0.04)
    }

    @Test("Highlight reconstruction amplifies surviving-channel contrast in yellow-clipped highlights")
    func recoversYellowClipContrastFromSurvivingBlueChannel() throws {
        guard MTLCreateSystemDefaultDevice() != nil else { return }
        // R & G plateau at 1.30 while surviving B rises from 0.70 to 0.95.
        let source = makeImage(width: 32, height: 16) { x, _ in
            x < 16 ? SIMD3(1.30, 1.30, 0.70) : SIMD3(1.30, 1.30, 0.95)
        }

        var baselineSettings = CameraRawSettings()
        baselineSettings.exposure2012 = -1.2
        baselineSettings.sourceHasHDRHeadroom = true

        var recoveredSettings = baselineSettings
        recoveredSettings.highlightReconstruction = 100

        let baseline = try #require(MetalEditPipeline.renderOffscreen(source: source, settings: baselineSettings))
        let recovered = try #require(MetalEditPipeline.renderOffscreen(source: source, settings: recoveredSettings))

        func luma(_ c: SIMD3<Float>) -> Float {
            0.2126 * c.x + 0.7152 * c.y + 0.0722 * c.z
        }

        let baseContrast = luma(sampleRGB(baseline, x: 24, y: 8)) - luma(sampleRGB(baseline, x: 8, y: 8))
        let recContrast = luma(sampleRGB(recovered, x: 24, y: 8)) - luma(sampleRGB(recovered, x: 8, y: 8))
        #expect(recContrast > baseContrast * 3.0, "expected surviving-channel detail amplification (base=\(baseContrast), rec=\(recContrast))")
    }

    @Test("Highlight reconstruction and per-image RAW decode profile round-trip through XMP and template/paste rules")
    func xmpRoundTripAndPolicy() throws {
        var settings = CameraRawSettings()
        settings.highlightReconstruction = 75
        settings.rawDecodeProfile = .linear

        #expect(!settings.isEmpty)
        #expect(settings.hasDevelopToneOrColorAdjustments)
        #expect(!MetalEditPipeline.isIdentitySettings(settings))

        // Only rawDecodeProfile set still marks hasDevelopToneOrColorAdjustments so loupe/thumbnail
        // decodes RAW via CIRAWFilter instead of embedded JPEG.
        var profileOnly = CameraRawSettings()
        profileOnly.rawDecodeProfile = .linear
        #expect(!profileOnly.isEmpty)
        #expect(profileOnly.hasDevelopToneOrColorAdjustments)

        var xmp = XMPData()
        XMPDataBuilder.applyCameraRaw(settings, imageAspect: nil, into: &xmp)
        let dict = ImageMetadata(xmp: xmp).asMetadataDict()
        let parsed = iptcMetadataFromDict(dict).cameraRaw
        #expect(parsed?.highlightReconstruction == 75)
        #expect(parsed?.rawDecodeProfile == .linear)

        // Removing the CRS block clears both app-private properties.
        XMPDataBuilder.removeCRSBlock(&xmp)
        let clearedDict = ImageMetadata(xmp: xmp).asMetadataDict()
        #expect(clearedDict[MetadataDictKey.highlightReconstruction] == nil)
        #expect(clearedDict[MetadataDictKey.rawDecodeProfile] == nil)

        // Templates preserve Highlight Reconstruction but do not overwrite target's RAW decode override.
        let template = DevelopTemplate(name: "Test Look", settings: settings)
        #expect(template.settings.highlightReconstruction == 75)
        #expect(template.settings.rawDecodeProfile == nil)
        var target = CameraRawSettings()
        target.rawDecodeProfile = .camera
        let applied = template.settingsForApplication(preserving: target)
        #expect(applied.highlightReconstruction == 75)
        #expect(applied.rawDecodeProfile == .camera)

        // Pasting settings without a rawDecodeProfile preserves target's override.
        var pasteSource = CameraRawSettings()
        pasteSource.exposure2012 = 1.0
        let pasted = CameraRawSettings.pastedResult(
            pasteSource,
            onto: target,
            includeCrop: false,
            maskIdentity: .fresh,
            watermarkIdentity: .fresh
        ).settings
        #expect(pasted.rawDecodeProfile == .camera)
    }

    @Test("Speculative RAW texture cache rejects promotion when RAW decode profile mismatches")
    @MainActor
    func speculativeCacheRejectsMismatchedProfile() throws {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue(),
              let pipeline = MetalLivePreviewPipeline(device: device, commandQueue: queue) else { return }
        let url = URL(fileURLWithPath: "/tmp/test-raw-profile-cache.dng")
        let img = makeImage(width: 16, height: 16) { _, _ in SIMD3(0.25, 0.25, 0.25) }
        let permit = try #require(pipeline.beginSpeculativePrecache())

        pipeline.precacheTexture(
            for: url,
            ciImage: img,
            exifOrientation: 1,
            decodeMaxPixelSize: 1024,
            rawDecodeProfile: .camera,
            permit: permit
        )

        #expect(pipeline.hasCachedTexture(for: url, exifOrientation: 1, decodeMaxPixelSize: 1024, rawDecodeProfile: .camera))
        #expect(!pipeline.hasCachedTexture(for: url, exifOrientation: 1, decodeMaxPixelSize: 1024, rawDecodeProfile: .linear))

        // Promoting with mismatched profile drops the stale entry and returns nil.
        let mismatch = pipeline.applyCachedTexture(
            for: url,
            exifOrientation: 1,
            decodeMaxPixelSize: 1024,
            rawDecodeProfile: .linear
        )
        #expect(mismatch == nil)
    }
}
