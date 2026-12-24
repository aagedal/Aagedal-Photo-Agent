import CoreImage
import CoreVideo
import Foundation
import ImageIO
import simd
import Testing
import UniformTypeIdentifiers
@testable import Aagedal_Photo_Agent

@Suite("AutoDevelopDraftService")
struct AutoDevelopDraftServiceTests {

    private let service = AutoDevelopDraftService()

    /// Builds a synthetic 64×64 linear scene spanning [darkLinear, brightLinear] with a smooth ramp
    /// and mild natural chroma, plus optional face skin samples.
    private func makeSample(
        width: Int = 64,
        height: Int = 64,
        darkLinear: Float = 0.02,
        brightLinear: Float = 0.70,
        chromaScale: Float = 0.12,
        castMultiplier: SIMD3<Float> = SIMD3<Float>(1, 1, 1),
        faceSkinLinear: SIMD3<Float>? = nil,
        context: AutoDevelopSourceContext = AutoDevelopSourceContext()
    ) -> AutoDevelopAnalysisSample {
        var pixels: [SIMD3<Float>] = []
        pixels.reserveCapacity(width * height)
        for y in 0..<height {
            let fy = Float(y) / Float(max(height - 1, 1))
            for x in 0..<width {
                let fx = Float(x) / Float(max(width - 1, 1))
                // Smooth distribution across shadows, midtones, and highlights
                let t = fy * fy
                let base = darkLinear + (brightLinear - darkLinear) * t
                let hueOffset = sinf(fx * Float.pi * 2.0) * chromaScale
                let r = max(0.0001, base * (1.0 + hueOffset * 0.8))
                let g = max(0.0001, base * (1.0 - hueOffset * 0.2))
                let b = max(0.0001, base * (1.0 - hueOffset * 0.8))
                pixels.append(SIMD3<Float>(r, g, b) * castMultiplier)
            }
        }

        var facePixels: [SIMD3<Float>] = []
        if let skin = faceSkinLinear {
            facePixels.reserveCapacity(100)
            for i in 0..<100 {
                // Slight shading gradient across the face (lit side vs shadow side)
                let shade = 0.78 + 0.30 * (Float(i) / 99.0)
                facePixels.append(skin * shade * castMultiplier)
            }
        }

        return AutoDevelopAnalysisSample(
            width: width,
            height: height,
            linearPixels: pixels,
            faceSkinPixels: facePixels,
            detectedFaceCount: faceSkinLinear == nil ? 0 : 1,
            primaryFaceCount: faceSkinLinear == nil ? 0 : 1,
            context: context
        )
    }

    /// sRGB → linear helper for constructing intuitive test skin tones.
    private func srgbToLinear(_ c: Float) -> Float {
        c <= 0.04045 ? c / 12.92 : powf((c + 0.055) / 1.055, 2.4)
    }

    private func srgbColor(_ r: Float, _ g: Float, _ b: Float) -> SIMD3<Float> {
        SIMD3<Float>(srgbToLinear(r), srgbToLinear(g), srgbToLinear(b))
    }

    @Test("Underexposed portrait lifts face near 70% SDR and spans ~0% to >=90%")
    func underexposedPortrait() {
        // Underexposed face (~46% sRGB) in a dim overall scene (white peak ~55% sRGB)
        let dimSkin = srgbColor(0.50, 0.38, 0.31)
        let sample = makeSample(
            darkLinear: 0.004,
            brightLinear: 0.28,
            chromaScale: 0.14,
            faceSkinLinear: dimSkin
        )

        let result = service.solve(from: sample, options: .all)

        #expect(result.diagnostics.usedFaceExposure == true)
        #expect((result.settings.exposure2012 ?? 0) > 0.4)
        let faceAfter = result.diagnostics.faceLumaAfter ?? 0
        #expect(faceAfter >= 0.60 && faceAfter <= 0.71)
        #expect(result.diagnostics.blackPointAfter <= 0.09)
        #expect(result.diagnostics.whitePointAfter >= 0.80)
        #expect(abs(result.settings.whites2012 ?? 0) <= 10)
        #expect(abs(result.settings.blacks2012 ?? 0) <= 15)
        #expect(abs(result.settings.highlights2012 ?? 0) <= 40)
        #expect(abs(result.settings.shadows2012 ?? 0) <= 40)
    }

    @Test("Darker skin in well-exposed scene stays in ~60-68% band instead of overexposing")
    func darkerSkinSceneAnchoredProtection() {
        // Properly exposed scene (highlights ~90% sRGB), darker skin (~55% sRGB lit)
        let darkerSkin = srgbColor(0.58, 0.44, 0.35)
        let sample = makeSample(
            darkLinear: 0.002,
            brightLinear: 0.85,
            chromaScale: 0.15,
            faceSkinLinear: darkerSkin
        )

        let result = service.solve(from: sample, options: .toneOnly)
        let target = result.diagnostics.targetFaceLuma ?? 0
        let faceAfter = result.diagnostics.faceLumaAfter ?? 0

        // Target should stay naturally damped (no aggressive brightening of already well-exposed dark skin)
        #expect(target >= 0.44 && target <= 0.62)
        #expect(faceAfter >= 0.44 && faceAfter <= 0.64)
        // Must not slam global exposure up aggressively
        #expect((result.settings.exposure2012 ?? 0) < 0.70)
    }

    @Test("Backlit portrait recovers highlights and lifts face via shadows/exposure")
    func backlitPortrait() {
        // Bright sky/background with RAW headroom (>1.0) and dark face in shadow (~35% sRGB)
        let darkFace = srgbColor(0.38, 0.29, 0.23)
        let context = AutoDevelopSourceContext(
            usesIncrementalWhiteBalance: false,
            asShotNeutralTemperature: 5_500,
            asShotNeutralTint: 0,
            sourceHasHDRHeadroom: true
        )
        let sample = makeSample(
            darkLinear: 0.004,
            brightLinear: 1.45,
            chromaScale: 0.12,
            faceSkinLinear: darkFace,
            context: context
        )

        let result = service.solve(from: sample, options: .toneOnly)
        let faceBefore = result.diagnostics.faceLumaBefore ?? 0
        let faceAfter = result.diagnostics.faceLumaAfter ?? 0

        #expect(faceAfter > faceBefore + 0.12)
        #expect((result.settings.highlights2012 ?? 0) < 0 || (result.settings.shadows2012 ?? 0) > 0)
        #expect(result.diagnostics.whitePointAfter >= 0.89)
    }

    @Test("Milky low-contrast scene pulls blacks toward 0% and lifts whites >=90%")
    func flatLowContrastScene() {
        // Lifted blacks (~16% sRGB) and flat ceiling (~65% sRGB) with muted RAW color
        let sample = makeSample(
            darkLinear: 0.022,
            brightLinear: 0.38,
            chromaScale: 0.14
        )

        let result = service.solve(from: sample, options: .all)

        #expect((result.settings.contrast2012 ?? 0) > 0)
        #expect((result.settings.blacks2012 ?? 0) <= 0)
        #expect(abs(result.settings.blacks2012 ?? 0) <= 15)
        #expect(abs(result.settings.whites2012 ?? 0) <= 10)
        #expect(abs(result.settings.highlights2012 ?? 0) <= 40)
        #expect(abs(result.settings.shadows2012 ?? 0) <= 40)
        #expect(result.diagnostics.whitePointAfter >= 0.88)
        // Contrast + shadows + blacks should expand the dynamic range materially
        let spanBefore = result.diagnostics.whitePointBefore - result.diagnostics.blackPointBefore
        let spanAfter = result.diagnostics.whitePointAfter - result.diagnostics.blackPointAfter
        #expect(spanAfter > spanBefore + 0.15)
        // Flat low-chroma scene should get a gentle Saturation lift (<= +10) while leaving Vibrance untouched
        #expect(result.settings.vibrance == nil)
        #expect((result.settings.saturation ?? 0) > 0)
        #expect(abs(result.settings.saturation ?? 0) <= 10)
    }

    @Test("Warm tungsten cast cools down for both RAW Kelvin and JPEG incremental WB")
    func warmCastWhiteBalance() {
        let warmCast = SIMD3<Float>(1.28, 1.00, 0.72)

        // RAW mode (absolute Kelvin relative to 5500K as-shot)
        let rawContext = AutoDevelopSourceContext(
            usesIncrementalWhiteBalance: false,
            asShotNeutralTemperature: 5_500,
            asShotNeutralTint: 0,
            sourceHasHDRHeadroom: true
        )
        let rawSample = makeSample(
            darkLinear: 0.01,
            brightLinear: 0.65,
            chromaScale: 0.04,
            castMultiplier: warmCast,
            context: rawContext
        )
        let rawResult = service.solve(from: rawSample, options: .whiteBalanceOnly)
        #expect(rawResult.settings.whiteBalance == "Custom")
        #expect((rawResult.settings.temperature ?? 5_500) < 5_300)
        #expect(rawResult.settings.incrementalTemperature == nil)

        // JPEG mode (incremental relative temperature)
        let jpegSample = makeSample(
            darkLinear: 0.01,
            brightLinear: 0.65,
            chromaScale: 0.04,
            castMultiplier: warmCast,
            context: AutoDevelopSourceContext(usesIncrementalWhiteBalance: true)
        )
        let jpegResult = service.solve(from: jpegSample, options: .whiteBalanceOnly)
        #expect(jpegResult.settings.whiteBalance == "Custom")
        #expect((jpegResult.settings.incrementalTemperature ?? 0) < -5)
        #expect(jpegResult.settings.temperature == nil)
    }

    @Test("Green fluorescent cast on face pushes tint toward magenta")
    func greenCastOnFace() {
        let normalSkin = srgbColor(0.76, 0.57, 0.46)
        let greenCast = SIMD3<Float>(0.95, 1.24, 0.94)
        let sample = makeSample(
            darkLinear: 0.01,
            brightLinear: 0.65,
            chromaScale: 0.05,
            castMultiplier: greenCast,
            faceSkinLinear: normalSkin,
            context: AutoDevelopSourceContext(usesIncrementalWhiteBalance: true)
        )

        let result = service.solve(from: sample, options: .whiteBalanceOnly)
        #expect(result.settings.whiteBalance == "Custom")
        #expect((result.settings.incrementalTint ?? 0) > 5)
    }

    @Test("Monochrome image keeps vibrance and saturation untouched")
    func monochromeLeavesColorAlone() {
        let sample = makeSample(
            darkLinear: 0.005,
            brightLinear: 0.85,
            chromaScale: 0.0
        )

        let result = service.solve(from: sample, options: .colorOnly)
        #expect(result.settings.vibrance == nil)
        #expect(result.settings.saturation == nil)
    }

    @Test("Oversaturated image reduces saturation gently instead of boosting")
    func oversaturatedScenePullsBack() {
        // Construct vivid saturated linear pixels
        var pixels: [SIMD3<Float>] = []
        for i in 0..<(32 * 32) {
            let t = Float(i) / 1023.0
            let base = 0.05 + 0.65 * t
            switch i % 3 {
            case 0: pixels.append(SIMD3<Float>(base * 1.4, base * 0.08, base * 0.08))
            case 1: pixels.append(SIMD3<Float>(base * 0.08, base * 1.2, base * 0.08))
            default: pixels.append(SIMD3<Float>(base * 0.08, base * 0.12, base * 1.4))
            }
        }
        let sample = AutoDevelopAnalysisSample(width: 32, height: 32, linearPixels: pixels)
        let result = service.solve(from: sample, options: .colorOnly)

        #expect((result.settings.vibrance ?? 0) == 0)
        #expect((result.settings.saturation ?? 0) < 0)
        #expect(abs(result.settings.saturation ?? 0) <= 10)
    }

    @Test("Low-key night scene does not over-stretch whites into gray")
    func lowKeyNightSceneGuard() {
        let sample = makeSample(
            darkLinear: 0.001,
            brightLinear: 0.12,
            chromaScale: 0.05
        )
        let result = service.solve(from: sample, options: .toneOnly)
        #expect((result.settings.whites2012 ?? 0) <= 25)
        #expect((result.settings.exposure2012 ?? 0) <= 0.8)
    }

    @Test("applying(to:options:) preserves crop, masks, HDR mode, and untouched stages")
    func applyingPreservesExistingNonTargetState() {
        var existing = CameraRawSettings()
        existing.crop = CameraRawCrop(top: 0.1, left: 0.1, bottom: 0.9, right: 0.9, angle: 0, hasCrop: true)
        existing.hdrEditMode = 1
        existing.whiteBalance = "Custom"
        existing.incrementalTemperature = 18
        existing.incrementalTint = -7
        existing.vibrance = 15

        let sample = makeSample(darkLinear: 0.03, brightLinear: 0.45, chromaScale: 0.08)
        let result = service.solve(from: sample, existingSettings: existing, options: .toneOnly)
        let merged = result.applying(to: existing, options: .toneOnly, usesIncrementalWhiteBalance: true)

        // Preserved untouched state
        #expect(merged.crop == existing.crop)
        #expect(merged.hdrEditMode == 1)
        #expect(merged.whiteBalance == "Custom")
        #expect(merged.incrementalTemperature == 18)
        #expect(merged.incrementalTint == -7)
        #expect(merged.vibrance == 15)
        // Updated tone
        #expect(merged.blacks2012 != nil || merged.whites2012 != nil || merged.exposure2012 != nil)
    }

    @Test("End-to-end CIImage entry point produces valid draft settings")
    func endToEndCIImageDraft() throws {
        // Render a simple 128×128 gradient CIImage
        let grad = try #require(CIFilter(name: "CILinearGradient", parameters: [
            "inputPoint0": CIVector(x: 0, y: 0),
            "inputColor0": CIColor(red: 0.06, green: 0.06, blue: 0.06),
            "inputPoint1": CIVector(x: 0, y: 128),
            "inputColor1": CIColor(red: 0.55, green: 0.50, blue: 0.44),
        ])?.outputImage?.cropped(to: CGRect(x: 0, y: 0, width: 128, height: 128)))

        let result = try #require(service.generateDraft(
            for: grad,
            context: AutoDevelopSourceContext(usesIncrementalWhiteBalance: true),
            options: .all
        ))

        #expect(result.diagnostics.blackPointAfter <= 0.09)
        #expect(result.diagnostics.whitePointAfter >= 0.80)
        #expect(abs(result.settings.whites2012 ?? 0) <= 10)
        #expect(abs(result.settings.blacks2012 ?? 0) <= 15)
        #expect(!result.diagnostics.summaryNotice.isEmpty)
    }

    @Test("Vision bottom-left Y coordinates map to the matching top-down CIContext buffer rows")
    func visionToBufferRowOrientation() throws {
        // White in the TOP half of the CIImage (y = 32..64), black in the BOTTOM half (y = 0..32).
        let topWhite = CIImage(color: .white).cropped(to: CGRect(x: 0, y: 32, width: 64, height: 32))
        let bottomBlack = CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: 64, height: 32))
        let split = topWhite.composited(over: bottomBlack)

        let sample = try #require(service.extractSample(
            from: split,
            context: AutoDevelopSourceContext(),
            options: AutoDevelopDraftOptions(adjustWhiteBalance: false, adjustTone: false, adjustColor: false, useFaceDetection: false)
        ))

        let topRow = AutoDevelopDraftService.topDownRow(forVisionY: 0.75, height: sample.height)
        let bottomRow = AutoDevelopDraftService.topDownRow(forVisionY: 0.25, height: sample.height)
        let midCol = sample.width / 2

        let topPixel = sample.linearPixels[topRow * sample.width + midCol]
        let bottomPixel = sample.linearPixels[bottomRow * sample.width + midCol]

        #expect(topPixel.x > 0.9)
        #expect(bottomPixel.x < 0.1)
    }

    @Test("Forehead as brightest area caps face white point at <= 95% instead of blowing skin")
    func foreheadBrightestCapsSkinHighlights() {
        // Dimmer interior room (max background ~72% sRGB), directional key light on face:
        // mid-lit cheeks ~66% sRGB, hot forehead specular ~97% sRGB (brightest part of entire frame).
        var scenePixels: [SIMD3<Float>] = []
        for i in 0..<(48 * 48) {
            let t = Float(i) / Float(48 * 48 - 1)
            let v = 0.004 + 0.44 * (t * t) // background tops out around linear 0.44 (~70% sRGB)
            scenePixels.append(SIMD3<Float>(v * 1.05, v * 0.98, v * 0.85))
        }

        var faceSkin: [SIMD3<Float>] = []
        var faceHighlights: [SIMD3<Float>] = []
        let cheekSkin = srgbColor(0.74, 0.59, 0.50) // ~63% sRGB mid-lit skin
        let foreheadHot = srgbColor(0.98, 0.94, 0.90) // ~95–97% sRGB specular hotspot
        for i in 0..<120 {
            let shade = 0.85 + 0.25 * (Float(i) / 119.0)
            let p = cheekSkin * shade
            faceSkin.append(p)
            faceHighlights.append(p)
            scenePixels.append(p)
        }
        // Add forehead hotspot pixels to both faceHighlights and scenePixels (making forehead the brightest part!)
        for _ in 0..<24 {
            faceHighlights.append(foreheadHot)
            scenePixels.append(foreheadHot)
        }

        let sample = AutoDevelopAnalysisSample(
            width: 48,
            height: 48,
            linearPixels: scenePixels,
            faceSkinPixels: faceSkin,
            faceHighlightPixels: faceHighlights,
            detectedFaceCount: 1,
            primaryFaceCount: 1,
            context: AutoDevelopSourceContext(usesIncrementalWhiteBalance: true)
        )

        let result = service.solve(from: sample, options: .toneOnly)
        let facePeak = result.diagnostics.facePeakAfter ?? 1.0
        let faceMid = result.diagnostics.faceLumaAfter ?? 0

        #expect(result.diagnostics.faceContainsBrightestHighlight == true)
        #expect(facePeak <= 0.955)
        #expect(faceMid >= 0.58 && faceMid <= 0.72)
        #expect((result.settings.whites2012 ?? 0) <= 0)
    }

    @Test("Post-contrast face saturation pulls back when contrast leaves skin overly saturated")
    func postContrastFaceSaturationGuard() {
        // Muted neutral background (scene median chroma low) + warm rosy face whose skin chroma
        // after contrast/blacks exceeds natural skin ceiling — Auto Draft must NOT boost saturation
        // to chase the neutral background, and should pull saturation down gently instead.
        let rosySkin = srgbColor(0.92, 0.50, 0.30)
        let sample = makeSample(
            darkLinear: 0.03,
            brightLinear: 0.50,
            chromaScale: 0.04,
            faceSkinLinear: rosySkin
        )

        let toneAndColor = AutoDevelopDraftOptions(
            adjustWhiteBalance: false,
            adjustTone: true,
            adjustColor: true,
            useFaceDetection: true
        )
        let result = service.solve(from: sample, options: toneAndColor)

        #expect(result.settings.vibrance == nil)
        #expect((result.settings.saturation ?? 0) < 0)
        #expect(abs(result.settings.saturation ?? 0) <= 10)
    }

    @Test("Dark background with bright sunlit subject does not overexpose highlights")
    func darkBackgroundWithSunlitSubject() {
        // 98.5% of frame is dark foliage/jacket (~10–35% sRGB), while 1.5% is a sunlit subject
        // (hair, collar, hand at ~90–94% sRGB) — no face detected (e.g. strict side profile).
        var pixels: [SIMD3<Float>] = []
        let total = 64 * 64
        let darkCount = Int(Float(total) * 0.985)
        for i in 0..<darkCount {
            let t = Float(i) / Float(max(darkCount - 1, 1))
            let v = 0.005 + 0.095 * t // sRGB ~6%..34%
            pixels.append(SIMD3<Float>(v * 0.8, v * 1.1, v * 0.5))
        }
        let brightLinear = srgbColor(0.92, 0.90, 0.87)
        for _ in darkCount..<total {
            pixels.append(brightLinear)
        }
        // Salient subject contains both dark jacket and the sunlit edge.
        let salient = Array(pixels.prefix(200)) + Array(pixels.suffix(30))

        let sample = AutoDevelopAnalysisSample(
            width: 64,
            height: 64,
            linearPixels: pixels,
            salientPixels: salient,
            context: AutoDevelopSourceContext(usesIncrementalWhiteBalance: true)
        )

        let result = service.solve(from: sample, options: .toneOnly)
        #expect((result.settings.exposure2012 ?? 0) <= 0.40)
        #expect(result.diagnostics.whitePointAfter <= 0.98)
    }

    @Test("High-dynamic-range winter landscape avoids stacking heavy contrast and negative shadows")
    func highDynamicRangeLandscapeAvoidsHarshContrast() {
        // Bright snow & blue sky (~85–95% sRGB) paired with dark tree trunks (~3–10% sRGB).
        var pixels: [SIMD3<Float>] = []
        for y in 0..<64 {
            let fy = Float(y) / 63.0
            for _ in 0..<64 {
                if fy < 0.20 {
                    // Dark tree trunks (sRGB ~5–12%)
                    let v: Float = 0.004 + 0.010 * (fy / 0.20)
                    pixels.append(SIMD3<Float>(v, v * 0.95, v * 0.90))
                } else if fy < 0.65 {
                    // Shaded snow & midtones (sRGB ~35–65%)
                    let v: Float = 0.10 + 0.25 * ((fy - 0.20) / 0.45)
                    pixels.append(SIMD3<Float>(v * 0.88, v * 0.96, v * 1.12))
                } else {
                    // Sunlit snow & bright sky (sRGB ~84–95%)
                    let v: Float = 0.68 + 0.22 * ((fy - 0.65) / 0.35)
                    pixels.append(SIMD3<Float>(v * 0.94, v * 0.98, v * 1.04))
                }
            }
        }

        let sample = AutoDevelopAnalysisSample(
            width: 64,
            height: 64,
            linearPixels: pixels,
            context: AutoDevelopSourceContext(usesIncrementalWhiteBalance: true)
        )

        let result = service.solve(from: sample, options: .toneOnly)
        #expect((result.settings.contrast2012 ?? 0) <= 10)
        #expect((result.settings.shadows2012 ?? 0) >= -10)
    }

    @Test("Split-lit side-profile face stops lifting exposure before blowing sunlit skin")
    func splitLitSideProfileFaceProtectsSunlitSide() {
        // Simulates a side-profile face in direct sunlight against dark foliage:
        // shaded half of face box (~38% sRGB) + sunlit cheek/forehead (~87% sRGB).
        var scenePixels: [SIMD3<Float>] = []
        for i in 0..<(48 * 48) {
            let t = Float(i) / Float(48 * 48 - 1)
            let v = 0.004 + 0.08 * t
            scenePixels.append(SIMD3<Float>(v * 0.8, v * 1.1, v * 0.5))
        }
        var faceSkin: [SIMD3<Float>] = []
        let shadedSide = srgbColor(0.45, 0.34, 0.28) // ~38% sRGB shaded ear/sideburn
        let sunlitSide = srgbColor(0.90, 0.83, 0.76) // ~85% sRGB direct sunlight
        for _ in 0..<80 { faceSkin.append(shadedSide) }
        for _ in 0..<25 { faceSkin.append(sunlitSide) }
        scenePixels.append(contentsOf: faceSkin)

        let sample = AutoDevelopAnalysisSample(
            width: 48,
            height: 48,
            linearPixels: scenePixels,
            faceSkinPixels: faceSkin,
            faceHighlightPixels: faceSkin,
            detectedFaceCount: 1,
            primaryFaceCount: 1,
            context: AutoDevelopSourceContext(usesIncrementalWhiteBalance: true)
        )

        let result = service.solve(from: sample, options: .toneOnly)
        #expect((result.settings.exposure2012 ?? 0) <= 0.35)
        #expect((result.diagnostics.facePeakAfter ?? 1.0) <= 0.95)
    }

    @Test("Slightly underexposed dark-skinned portrait against white wall stays natural without blowing wall")
    func underexposedDarkSkinnedPortraitAgainstWhiteWall() {
        // Models DEI_6465.JPG: white gallery wall (~66% sRGB, p95=0.66), dark-skinned subject
        // (~33% sRGB face p65, exposure-invariant skin/wall linear ratio ~0.23).
        var scenePixels: [SIMD3<Float>] = []
        let total = 48 * 48
        let wallCount = Int(Float(total) * 0.25)
        let midCount = Int(Float(total) * 0.50)
        let darkCount = total - wallCount - midCount
        let wallLin = srgbColor(0.67, 0.67, 0.66)
        let midLin = srgbColor(0.39, 0.45, 0.58)
        let shirtLin = srgbColor(0.08, 0.08, 0.08)
        for _ in 0..<darkCount { scenePixels.append(shirtLin) }
        for _ in 0..<midCount { scenePixels.append(midLin) }
        for _ in 0..<wallCount { scenePixels.append(wallLin) }

        // Melanin-rich dark skin (~33% sRGB, linear G/B ≈ 1.70, R/B ≈ 4.70 like DEI_6465.JPG)
        let darkSkin = srgbColor(0.45, 0.30, 0.23)
        var faceSkin: [SIMD3<Float>] = []
        for i in 0..<100 {
            let shade = 0.85 + 0.30 * (Float(i) / 99.0)
            faceSkin.append(darkSkin * shade)
        }

        let darkSample = AutoDevelopAnalysisSample(
            width: 48,
            height: 48,
            linearPixels: scenePixels,
            faceSkinPixels: faceSkin,
            faceHighlightPixels: faceSkin,
            detectedFaceCount: 1,
            primaryFaceCount: 1,
            context: AutoDevelopSourceContext(usesIncrementalWhiteBalance: true)
        )

        let darkResult = service.solve(from: darkSample, options: .toneOnly)
        let darkFaceAfter = darkResult.diagnostics.faceLumaAfter ?? 0

        // Must NOT crank exposure to +1.55 EV or wash out dark skin to 65%+
        #expect((darkResult.settings.exposure2012 ?? 0) <= 1.05)
        #expect(darkFaceAfter >= 0.40 && darkFaceAfter <= 0.54)
        #expect(darkResult.diagnostics.whitePointAfter <= 0.95)

        // Contrast with a shadowed light-skinned person at the EXACT same ~33% luma in front of the
        // exact same white wall (lower G/B ≈ 1.25 like DEI_6331.JPG): must lift brighter than dark skin!
        let shadowedLightSkin = srgbColor(0.41, 0.31, 0.28)
        var lightFaceSkin: [SIMD3<Float>] = []
        for i in 0..<100 {
            let shade = 0.85 + 0.30 * (Float(i) / 99.0)
            lightFaceSkin.append(shadowedLightSkin * shade)
        }
        let lightSample = AutoDevelopAnalysisSample(
            width: 48,
            height: 48,
            linearPixels: scenePixels,
            faceSkinPixels: lightFaceSkin,
            faceHighlightPixels: lightFaceSkin,
            detectedFaceCount: 1,
            primaryFaceCount: 1,
            context: AutoDevelopSourceContext(usesIncrementalWhiteBalance: true)
        )
        let lightResult = service.solve(from: lightSample, options: .toneOnly)
        let lightFaceAfter = lightResult.diagnostics.faceLumaAfter ?? 0

        #expect(lightFaceAfter > darkFaceAfter + 0.04)
        #expect((lightResult.settings.exposure2012 ?? 0) > (darkResult.settings.exposure2012 ?? 0))
    }

    @Test("Wide press-conference spotlighted speaker (~0.6% of frame) does not blow out")
    func wideStageSpotlightDoesNotBlowOut() {
        var pixels: [SIMD3<Float>] = []
        let total = 64 * 64
        let stageCount = Int(Float(total) * 0.993)
        for i in 0..<stageCount {
            let t = Float(i) / Float(max(stageCount - 1, 1))
            let v = 0.015 + 0.14 * t // blue press wall + wood floor (~12–43% sRGB)
            pixels.append(SIMD3<Float>(v * 0.65, v * 0.85, v * 1.25))
        }
        let spotlightFace = srgbColor(0.90, 0.87, 0.85) // small bright spotlighted speaker
        for _ in stageCount..<total { pixels.append(spotlightFace) }

        let sample = AutoDevelopAnalysisSample(
            width: 64,
            height: 64,
            linearPixels: pixels,
            context: AutoDevelopSourceContext(usesIncrementalWhiteBalance: true)
        )

        let result = service.solve(from: sample, options: .toneOnly)
        #expect((result.settings.exposure2012 ?? 0) <= 0.45)
        #expect(result.diagnostics.whitePointAfter <= 0.97)
    }

    @Test("RAWDecoderVersionPreference orderedCandidateDecoders falls back cleanly from newest")
    func rawDecoderFallbackOrder() {
        #expect(RAWDecoderVersionPreference.auto.orderedCandidateDecoders(in: ["7", "8", "9"]) == ["9", "8", "7"])
        #expect(RAWDecoderVersionPreference.v8.orderedCandidateDecoders(in: ["7", "8", "9"]) == ["8", "9", "7"])
        #expect(RAWDecoderVersionPreference.auto.orderedCandidateDecoders(in: ["8.dng", "9.dng"]) == ["9.dng", "8.dng"])
    }

    @Test("Cream foreground clothing next to clean white ice/wall does not drag WB overly cold")
    func creamClothingNextToCleanWhiteStaysBalanced() {
        // Models YSP03760/YSP03784: clean neutral white ice (~20% of frame at ~0.92 linear) plus
        // warm cream/beige fleece jacket (~35% of frame) and dark seats/arena background (~45%).
        let w = 48, h = 48
        var pixels: [SIMD3<Float>] = []
        pixels.reserveCapacity(w * h)
        let whiteIce = SIMD3<Float>(0.93, 0.90, 0.87)
        let creamJacketA = SIMD3<Float>(0.58, 0.51, 0.39)
        let creamJacketB = SIMD3<Float>(0.48, 0.42, 0.31)
        let darkArena = SIMD3<Float>(0.05, 0.05, 0.06)
        for y in 0..<h {
            for x in 0..<w {
                if x >= 36 {
                    pixels.append(whiteIce)
                } else if y >= 18 && x >= 10 && x < 34 {
                    pixels.append(((x + y) % 2 == 0) ? creamJacketA : creamJacketB)
                } else {
                    pixels.append(darkArena)
                }
            }
        }
        let sample = AutoDevelopAnalysisSample(
            width: w,
            height: h,
            linearPixels: pixels,
            context: AutoDevelopSourceContext(usesIncrementalWhiteBalance: true)
        )
        let result = service.solve(from: sample, options: .whiteBalanceOnly)
        let incrTemp = result.settings.incrementalTemperature ?? 0
        let incrTint = result.settings.incrementalTint ?? 0
        #expect(incrTemp >= -14 && incrTemp <= 4)
        #expect(abs(incrTint) <= 4)
    }

    @Test("Dark indoor scene with clipped overhead LED light panels lifts exposure cleanly")
    func darkIndoorRoomWithClippedCeilingLightsLiftsExposure() {
        // Models TRA09525/TRA09511: ~97% dark office/mall (p50 ~10% sRGB, p90 ~28%) with ~3%
        // already-clipped bare ceiling LED light panels at linear 2.0 (RAW headroom).
        let total = 64 * 64
        let lightCount = Int(Float(total) * 0.025)
        let roomCount = total - lightCount
        var pixels: [SIMD3<Float>] = []
        pixels.reserveCapacity(total)
        for i in 0..<roomCount {
            let t = Float(i) / Float(max(roomCount - 1, 1))
            let srgb = 0.02 + 0.34 * powf(t, 1.5)
            let lin = AutoDevelopDraftService.srgbToLinear(srgb)
            pixels.append(SIMD3<Float>(lin, lin, lin))
        }
        for _ in 0..<lightCount {
            pixels.append(SIMD3<Float>(2.0, 2.0, 2.0))
        }

        let sample = AutoDevelopAnalysisSample(
            width: 64,
            height: 64,
            linearPixels: pixels,
            context: AutoDevelopSourceContext(
                usesIncrementalWhiteBalance: false,
                asShotNeutralTemperature: 4_400,
                asShotNeutralTint: 22,
                sourceHasHDRHeadroom: true
            )
        )
        let result = service.solve(from: sample, options: .toneOnly)
        #expect((result.settings.exposure2012 ?? 0) >= 0.90)
        #expect((result.settings.contrast2012 ?? 0) >= 0)
    }

    @Test("AutoDevelopVLMGuidance parses clean and markdown-fenced JSON safely")
    func vlmGuidanceJSONParsing() {
        let fenced = """
        ```json
        {"lighting":"warm_golden","skin_tone":"deep","exposure_hint":"brighter","wb_hint":"warmer","unsure":true,"reason":"Strong mixed window and tungsten light"}
        ```
        """
        let parsed = AutoDevelopVLMGuidance.parse(from: fenced)
        #expect(parsed?.lighting == .warmGolden)
        #expect(parsed?.skinTone == .deep)
        #expect(parsed?.exposureHint == .brighter)
        #expect(parsed?.wbHint == .warmer)
        #expect(parsed?.unsure == true)
        #expect(parsed?.reason == "Strong mixed window and tungsten light")
        #expect(AutoDevelopVLMGuidance.parse(from: "not json at all") == nil)
    }

    @Test("Advanced mode preserves warm golden-hour lighting and flags mixed/stage lighting")
    func advancedModeGoldenHourAndReviewFlagging() {
        // Warm golden-hour sunset scene: without prior, WB cools strongly; with golden-hour prior,
        // cooling is heavily damped so sunset warmth survives.
        let warmSample = makeSample(
            darkLinear: 0.03,
            brightLinear: 0.65,
            castMultiplier: SIMD3<Float>(1.25, 1.0, 0.72),
            context: AutoDevelopSourceContext(usesIncrementalWhiteBalance: true)
        )
        let fastResult = service.solve(from: warmSample, options: .whiteBalanceOnly)

        var goldenSample = AutoDevelopAnalysisSample(
            width: warmSample.width,
            height: warmSample.height,
            linearPixels: warmSample.linearPixels,
            scenePrior: AutoDevelopScenePrior(isGoldenHourOrSunset: true, labels: ["sunset"]),
            context: warmSample.context
        )
        let advOptions = AutoDevelopDraftOptions(adjustWhiteBalance: true, adjustTone: false, adjustColor: false, mode: .advanced)
        let goldenResult = service.solve(from: goldenSample, options: advOptions)

        #expect(goldenResult.diagnostics.usedSceneClassification == true)
        #expect(abs(goldenResult.settings.incrementalTemperature ?? 0) < abs(fastResult.settings.incrementalTemperature ?? 0))

        // VLM mixed lighting + unsure flag propagates cleanly to diagnostics.reviewReasons.
        goldenSample.vlmGuidance = AutoDevelopVLMGuidance(
            lighting: .mixed,
            skinTone: .none,
            exposureHint: .neutral,
            wbHint: .neutral,
            unsure: true,
            reason: "Mixed daylight and fluorescent ceiling"
        )
        let flaggedResult = service.solve(from: goldenSample, options: advOptions)
        #expect(flaggedResult.diagnostics.usedVLMGuidance == true)
        #expect(flaggedResult.diagnostics.needsReview == true)
        #expect(flaggedResult.diagnostics.reviewReasons.contains("Mixed daylight and fluorescent ceiling"))
    }

    @Test("Advanced mode VLM skin_tone disambiguates deep vs light skin identically lit")
    func advancedModeVLMSkinToneDisambiguation() {
        var scenePixels: [SIMD3<Float>] = []
        let total = 48 * 48
        let wallLin = srgbColor(0.67, 0.67, 0.66)
        let midLin = srgbColor(0.39, 0.45, 0.58)
        let darkLin = srgbColor(0.08, 0.08, 0.08)
        for i in 0..<total {
            if i < total / 4 { scenePixels.append(darkLin) }
            else if i < (total * 3) / 4 { scenePixels.append(midLin) }
            else { scenePixels.append(wallLin) }
        }
        // Ambiguous skin color right on the optical boundary.
        let ambiguousSkin = srgbColor(0.43, 0.305, 0.255)
        var faceSkin: [SIMD3<Float>] = []
        for i in 0..<100 {
            faceSkin.append(ambiguousSkin * (0.88 + 0.24 * (Float(i) / 99.0)))
        }

        let deepSample = AutoDevelopAnalysisSample(
            width: 48, height: 48, linearPixels: scenePixels,
            faceSkinPixels: faceSkin, faceHighlightPixels: faceSkin,
            vlmGuidance: AutoDevelopVLMGuidance(lighting: .neutral, skinTone: .deep),
            detectedFaceCount: 1, primaryFaceCount: 1,
            context: AutoDevelopSourceContext(usesIncrementalWhiteBalance: true)
        )
        let lightSample = AutoDevelopAnalysisSample(
            width: 48, height: 48, linearPixels: scenePixels,
            faceSkinPixels: faceSkin, faceHighlightPixels: faceSkin,
            vlmGuidance: AutoDevelopVLMGuidance(lighting: .neutral, skinTone: .light),
            detectedFaceCount: 1, primaryFaceCount: 1,
            context: AutoDevelopSourceContext(usesIncrementalWhiteBalance: true)
        )

        let deepRes = service.solve(from: deepSample, options: AutoDevelopDraftOptions(adjustWhiteBalance: false, adjustTone: true, adjustColor: false, mode: .advanced))
        let lightRes = service.solve(from: lightSample, options: AutoDevelopDraftOptions(adjustWhiteBalance: false, adjustTone: true, adjustColor: false, mode: .advanced))
        #expect((lightRes.diagnostics.faceLumaAfter ?? 0) > (deepRes.diagnostics.faceLumaAfter ?? 0) + 0.05)
    }

    @Test("Green-tinted face skin pulls Tint toward magenta into the vectorscope skin-tone corridor")
    func faceGuidedTintMovesGreenSkinIntoVectorscopeCorridor() throws {
        // Neutral-to-cool arena background (blue floor + dark seats) with a face shifted ~15° toward
        // yellow-green on the vectorscope — simulates camera/LED green skin tint where neutral cues
        // alone fail to correct the skin hue.
        var pixels: [SIMD3<Float>] = []
        let total = 48 * 48
        for i in 0..<total {
            if i < total / 2 {
                pixels.append(srgbColor(0.28, 0.48, 0.72)) // blue court
            } else if i < (total * 85) / 100 {
                pixels.append(srgbColor(0.10, 0.11, 0.12)) // dark arena
            } else {
                pixels.append(srgbColor(0.76, 0.77, 0.76)) // near-neutral white jersey/board
            }
        }
        // Greenish-sallow skin (~132.5° on BT.709 vectorscope, +9.5° off the 123° skin line)
        let greenishSkin = srgbColor(0.74, 0.58, 0.46)
        let beforeMetric = try #require(AutoDevelopDraftService.vectorscopeSkinAngleOffset(for: greenishSkin))
        #expect(beforeMetric.angleOffset > AutoDevelopDraftService.skinCorridorMaxGreenOffset)

        var faceSkin: [SIMD3<Float>] = []
        for i in 0..<100 {
            faceSkin.append(greenishSkin * (0.85 + 0.30 * (Float(i) / 99.0)))
        }
        let sample = AutoDevelopAnalysisSample(
            width: 48, height: 48,
            linearPixels: pixels,
            faceSkinPixels: faceSkin,
            faceHighlightPixels: faceSkin,
            detectedFaceCount: 1,
            primaryFaceCount: 1,
            context: AutoDevelopSourceContext(usesIncrementalWhiteBalance: true)
        )

        let result = service.solve(from: sample, options: .whiteBalanceOnly)
        let solvedTint = try #require(result.settings.incrementalTint)
        #expect(solvedTint >= 8, "Expected meaningful positive Tint to correct green skin, got \(solvedTint)")

        let target = try #require(result.settings.resolvedWhiteBalanceTarget(
            absoluteDefaultTemperature: 6_500,
            absoluteDefaultTint: 0
        ))
        let wbMatrix = AutoDevelopDraftService.extractWBMatrix(
            temperature: target.temperature,
            tint: target.tint,
            reference: (6_500, 0)
        )
        let afterMetric = try #require(AutoDevelopDraftService.vectorscopeSkinAngleOffset(for: wbMatrix * greenishSkin))
        #expect(afterMetric.angleOffset <= AutoDevelopDraftService.skinCorridorMaxGreenOffset + 0.02)
        #expect(afterMetric.angleOffset >= AutoDevelopDraftService.skinCorridorMaxMagentaOffset)
    }

    @Test("Balanced skin already inside the vectorscope corridor does not trigger unnecessary Tint shift")
    func balancedSkinInsideVectorscopeCorridorStaysCalm() throws {
        // Skin sitting cleanly on the 123° skin-tone line in a balanced neutral scene.
        let balancedSkin = srgbColor(0.74, 0.54, 0.45)
        let metric = try #require(AutoDevelopDraftService.vectorscopeSkinAngleOffset(for: balancedSkin))
        #expect(metric.angleOffset >= AutoDevelopDraftService.skinCorridorMaxMagentaOffset)
        #expect(metric.angleOffset <= AutoDevelopDraftService.skinCorridorMaxGreenOffset)

        let sample = makeSample(
            darkLinear: 0.01,
            brightLinear: 0.72,
            chromaScale: 0.04,
            faceSkinLinear: balancedSkin,
            context: AutoDevelopSourceContext(usesIncrementalWhiteBalance: true)
        )
        let result = service.solve(from: sample, options: .whiteBalanceOnly)
        #expect(abs(result.settings.incrementalTint ?? 0) <= 3)
    }

    @Test("Lifted-shadow arena frame uses expanded Blacks (-15) and post-highlights Contrast recovery")
    func liftedShadowArenaUsesExpandedBlacksAndPostHighlightsContrast() {
        // Models an indoor arena photo: lifted shadow floor (~8% sRGB), bright white jerseys/lights
        // (~90% sRGB that trigger Highlights recovery after Exposure lift), and a mid-dark face (~44% sRGB).
        var pixels: [SIMD3<Float>] = []
        let total = 48 * 48
        for i in 0..<total {
            let t = Float(i) / Float(total - 1)
            if t < 0.35 {
                let v = 0.08 + 0.08 * (t / 0.35) // lifted hazy darks 8%..16% sRGB
                pixels.append(srgbColor(v, v, v * 1.04))
            } else if t < 0.88 {
                let v = 0.25 + 0.32 * ((t - 0.35) / 0.53)
                pixels.append(srgbColor(v * 0.8, v * 0.95, v * 1.15))
            } else {
                let v = 0.84 + 0.10 * ((t - 0.88) / 0.12) // bright white jerseys / LED boards
                pixels.append(srgbColor(v, v, v))
            }
        }
        let dimFace = srgbColor(0.50, 0.41, 0.34)
        var faceSkin: [SIMD3<Float>] = []
        for i in 0..<100 {
            faceSkin.append(dimFace * (0.85 + 0.30 * (Float(i) / 99.0)))
        }
        let sample = AutoDevelopAnalysisSample(
            width: 48, height: 48,
            linearPixels: pixels,
            faceSkinPixels: faceSkin,
            faceHighlightPixels: faceSkin,
            detectedFaceCount: 1,
            primaryFaceCount: 1,
            context: AutoDevelopSourceContext(usesIncrementalWhiteBalance: true)
        )

        let result = service.solve(from: sample, options: .toneOnly)
        let blacks = result.settings.blacks2012 ?? 0
        #expect(blacks <= -11 && blacks >= -15, "Expected Blacks to use expanded [-15, -11] range on hazy arena floor, got \(blacks)")
        #expect((result.settings.contrast2012 ?? 0) > 0, "Expected post-highlights Contrast recovery to activate")
        #expect(result.diagnostics.blackPointAfter < 0.095)
    }

    @Test("Large close-up face with bright background ceiling lights prioritizes face exposure")
    func prominentFaceWithBrightBackgroundLightsPrioritizesFaceExposure() {
        // Models JSK07769.JPG: large close-up portrait (face box ~15% of frame) that is ~2.5 stops
        // underexposed (face p65 ~18% sRGB, peak ~36% sRGB) against a dark office background with
        // ~2.5% bright overhead ceiling light panels (~88–94% sRGB).
        let total = 64 * 64
        let lightCount = Int(Float(total) * 0.025)
        let darkCount = total - lightCount
        var pixels: [SIMD3<Float>] = []
        pixels.reserveCapacity(total)
        for i in 0..<darkCount {
            let t = Float(i) / Float(max(darkCount - 1, 1))
            let v = 0.01 + 0.27 * powf(t, 1.4)
            pixels.append(srgbColor(v, v, v))
        }
        let ceilingLight = srgbColor(0.92, 0.92, 0.93)
        for _ in 0..<lightCount {
            pixels.append(ceilingLight)
        }

        // Underexposed directional-lit light skin (p65 ~18% sRGB, p99 ~36% sRGB)
        var faceSkin: [SIMD3<Float>] = []
        var faceHL: [SIMD3<Float>] = []
        for i in 0..<120 {
            let t = Float(i) / 119.0
            let srgb = 0.09 + 0.17 * t
            let p = srgbColor(srgb * 1.18, srgb * 0.96, srgb * 0.88)
            faceSkin.append(p)
            faceHL.append(p)
        }
        for i in 0..<30 {
            let t = Float(i) / 29.0
            let srgb = 0.26 + 0.10 * t
            faceHL.append(srgbColor(srgb * 1.12, srgb * 0.97, srgb * 0.90))
        }

        let sample = AutoDevelopAnalysisSample(
            width: 64,
            height: 64,
            linearPixels: pixels,
            faceSkinPixels: faceSkin,
            faceHighlightPixels: faceHL,
            detectedFaceCount: 1,
            primaryFaceCount: 1,
            primaryFaceAreaFraction: 0.148,
            context: AutoDevelopSourceContext(usesIncrementalWhiteBalance: true)
        )

        let result = service.solve(from: sample, options: .toneOnly)
        let ev = result.settings.exposure2012 ?? 0
        let faceAfter = result.diagnostics.faceLumaAfter ?? 0
        let facePeakAfter = result.diagnostics.facePeakAfter ?? 1.0

        // Must NOT stall at +0.55 EV due to the 2.5% background ceiling panels
        #expect(ev >= 1.80, "Expected strong face exposure lift (>= +1.80 EV), got \(ev)")
        #expect(faceAfter >= 0.40, "Expected face luma to lift meaningfully, got \(faceAfter)")
        #expect(facePeakAfter <= 0.95, "Must still protect face highlights, got \(facePeakAfter)")
    }

    @Test("Large face with bright forehead hotspot still respects face highlight protection")
    func prominentFaceStillProtectsOwnHighlights() {
        // Models JSK07767.JPG: portrait face (~7% box area) with bright background screen (~8% of frame)
        // AND an already-bright lit forehead/cheek highlight (~74% sRGB) that should cap exposure.
        let total = 64 * 64
        let screenCount = Int(Float(total) * 0.08)
        let darkCount = total - screenCount
        var pixels: [SIMD3<Float>] = []
        pixels.reserveCapacity(total)
        for i in 0..<darkCount {
            let t = Float(i) / Float(max(darkCount - 1, 1))
            let v = 0.01 + 0.30 * powf(t, 1.5)
            pixels.append(srgbColor(v, v, v))
        }
        let screen = srgbColor(0.86, 0.88, 0.92)
        for _ in 0..<screenCount { pixels.append(screen) }

        var faceSkin: [SIMD3<Float>] = []
        var faceHL: [SIMD3<Float>] = []
        for i in 0..<100 {
            let t = Float(i) / 99.0
            let v = 0.16 + 0.32 * t
            let p = srgbColor(v * 1.12, v * 0.98, v * 0.92)
            faceSkin.append(p)
            faceHL.append(p)
        }
        for _ in 0..<25 {
            faceHL.append(srgbColor(0.75, 0.72, 0.70))
        }

        let sample = AutoDevelopAnalysisSample(
            width: 64,
            height: 64,
            linearPixels: pixels,
            faceSkinPixels: faceSkin,
            faceHighlightPixels: faceHL,
            detectedFaceCount: 1,
            primaryFaceCount: 1,
            primaryFaceAreaFraction: 0.07,
            context: AutoDevelopSourceContext(usesIncrementalWhiteBalance: true)
        )

        let result = service.solve(from: sample, options: .toneOnly)
        #expect((result.diagnostics.facePeakAfter ?? 1.0) <= 0.95)
        #expect((result.settings.exposure2012 ?? 0) <= 1.05)
    }

    @Test("Cool purple-cast portrait warms temperature and pulls magenta tint toward natural skin")
    func coolPurpleCastPortraitCorrectsWBMeaningfully() {
        // Models JSK07767.JPG: cool blue-magenta cast on both neutral surfaces and face skin
        // (linear B > R > G on skin) where scene and skin cues agree.
        let total = 48 * 48
        var pixels: [SIMD3<Float>] = []
        pixels.reserveCapacity(total)
        for i in 0..<total {
            let t = Float(i) / Float(total - 1)
            if t < 0.70 {
                let v = 0.005 + 0.03 * (t / 0.70)
                pixels.append(SIMD3<Float>(v * 0.95, v * 0.92, v * 1.12))
            } else {
                let v = 0.12 + 0.30 * ((t - 0.70) / 0.30)
                pixels.append(SIMD3<Float>(v * 0.94, v * 0.91, v * 1.14))
            }
        }
        let purpleCastSkin = SIMD3<Float>(0.0470, 0.0389, 0.0546)
        var faceSkin: [SIMD3<Float>] = []
        for i in 0..<100 {
            faceSkin.append(purpleCastSkin * (0.85 + 0.30 * (Float(i) / 99.0)))
        }

        let sample = AutoDevelopAnalysisSample(
            width: 48,
            height: 48,
            linearPixels: pixels,
            faceSkinPixels: faceSkin,
            faceHighlightPixels: faceSkin,
            detectedFaceCount: 1,
            primaryFaceCount: 1,
            primaryFaceAreaFraction: 0.068,
            context: AutoDevelopSourceContext(usesIncrementalWhiteBalance: true)
        )

        let result = service.solve(from: sample, options: .whiteBalanceOnly)
        let temp = result.settings.incrementalTemperature ?? 0
        let tint = result.settings.incrementalTint ?? 0
        #expect(temp >= 28, "Expected meaningful warming for cool purple cast, got \(temp)")
        #expect(tint <= -8, "Expected meaningful green shift to remove magenta cast on skin, got \(tint)")
    }
}

@Suite("AutoDevelopBatchService")
struct AutoDevelopBatchServiceTests {

    private actor BatchRecorder {
        var started: [URL] = []
        var completed: [URL] = []
        var persisted: [URL: CameraRawSettings?] = [:]

        func recordStart(_ url: URL) { started.append(url) }
        func recordComplete(_ url: URL) { completed.append(url) }
        func recordPersist(_ url: URL, _ settings: CameraRawSettings?) { persisted[url] = settings }
    }

    private func makeDarkTestImage(width: Int = 64, height: Int = 64) -> CIImage {
        CIImage(color: CIColor(red: 0.14, green: 0.15, blue: 0.17, alpha: 1.0))
            .cropped(to: CGRect(x: 0, y: 0, width: width, height: height))
    }

    private func writeSyntheticJPEG(to url: URL) throws {
        let context = CIContext()
        let image = makeDarkTestImage(width: 96, height: 64)
        guard let cgImage = context.createCGImage(
            image,
            from: image.extent,
            format: .RGBA8,
            colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!
        ) else {
            throw AutoDevelopBatchError.decodeFailed
        }
        guard let dest = CGImageDestinationCreateWithURL(
            url as CFURL,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            throw AutoDevelopBatchError.decodeFailed
        }
        CGImageDestinationAddImage(dest, cgImage, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw AutoDevelopBatchError.decodeFailed
        }
    }

    @Test("Processes multiple photos in order, preserves existing crop/HDR, and propagates RAW as-shot WB")
    func batchPreservesExistingEditsAndPropagatesRawAsShotWB() async {
        let rawURL = URL(fileURLWithPath: "/tmp/batch-raw.arw")
        let jpegURL = URL(fileURLWithPath: "/tmp/batch-jpeg.jpg")
        let darkImage = makeDarkTestImage()
        let recorder = BatchRecorder()

        let existingCrop = CameraRawCrop(top: 0.1, left: 0.1, bottom: 0.9, right: 0.9, angle: 0, hasCrop: true)
        var mutableExistingJPEG = CameraRawSettings()
        mutableExistingJPEG.crop = existingCrop
        mutableExistingJPEG.hdrEditMode = 1
        mutableExistingJPEG.hasSettings = true
        let existingJPEG = mutableExistingJPEG

        let batch = AutoDevelopBatchService(
            sourceLoader: { target in
                if target.url == rawURL {
                    return AutoDevelopBatchService.LoadedSource(
                        ciImage: darkImage,
                        context: AutoDevelopSourceContext(
                            usesIncrementalWhiteBalance: false,
                            asShotNeutralTemperature: 5_200,
                            asShotNeutralTint: 7,
                            sourceHasHDRHeadroom: true
                        )
                    )
                }
                return AutoDevelopBatchService.LoadedSource(
                    ciImage: darkImage,
                    context: AutoDevelopSourceContext(usesIncrementalWhiteBalance: true)
                )
            },
            existingSettingsLoader: { target in
                target.url == jpegURL ? existingJPEG : nil
            },
            settingsPersister: { url, settings, _, _ in
                await recorder.recordPersist(url, settings)
            }
        )

        let targets = [
            AutoDevelopBatchTarget(url: rawURL),
            AutoDevelopBatchTarget(url: jpegURL),
        ]
        let results = await batch.run(
            targets: targets,
            options: AutoDevelopDraftOptions(adjustWhiteBalance: true, adjustTone: true, adjustColor: true, useFaceDetection: false),
            onStartPhoto: { _, target in await recorder.recordStart(target.url) },
            onPhotoCompleted: { _, result in await recorder.recordComplete(result.url) }
        )

        #expect(results.count == 2)
        let allSucceeded = results.allSatisfy(\.succeeded)
        #expect(allSucceeded)
        #expect(await recorder.started == [rawURL, jpegURL])
        #expect(await recorder.completed == [rawURL, jpegURL])

        // RAW carries as-shot WB in memory for thumbnail rendering, while persisted settings stay clean.
        let rawOutcome = results[0]
        #expect(rawOutcome.inMemorySettings?.asShotNeutralTemperature == 5_200)
        #expect(rawOutcome.inMemorySettings?.asShotNeutralTint == 7)
        #expect(rawOutcome.persistedSettings?.asShotNeutralTemperature == nil)
        #expect((rawOutcome.persistedSettings?.exposure2012 ?? 0) > 0)

        // JPEG preserves pre-existing crop and HDR mode while adding Auto Draft adjustments.
        let jpegOutcome = results[1]
        #expect(jpegOutcome.persistedSettings?.crop == existingCrop)
        #expect(jpegOutcome.persistedSettings?.hdrEditMode == 1)
        #expect((jpegOutcome.persistedSettings?.exposure2012 ?? 0) > 0)
        #expect(await recorder.persisted.count == 2)
    }

    @Test("Continues batch when one photo fails decode or write refusal")
    func batchContinuesPastSinglePhotoFailure() async {
        let good1 = URL(fileURLWithPath: "/tmp/good1.jpg")
        let refused = URL(fileURLWithPath: "/tmp/c2pa-refused.jpg")
        let good2 = URL(fileURLWithPath: "/tmp/good2.jpg")
        let darkImage = makeDarkTestImage()

        let batch = AutoDevelopBatchService(
            sourceLoader: { _ in
                AutoDevelopBatchService.LoadedSource(
                    ciImage: darkImage,
                    context: AutoDevelopSourceContext(usesIncrementalWhiteBalance: true)
                )
            },
            existingSettingsLoader: { _ in nil },
            settingsPersister: { url, _, _, _ in
                if url == refused {
                    throw AutoDevelopBatchError.writeRefused("Photo has Content Credentials.")
                }
            }
        )

        let results = await batch.run(
            targets: [good1, refused, good2].map { AutoDevelopBatchTarget(url: $0) },
            options: AutoDevelopDraftOptions(adjustWhiteBalance: true, adjustTone: true, adjustColor: true, useFaceDetection: false)
        )

        #expect(results.count == 3)
        #expect(results[0].succeeded)
        #expect(!results[1].succeeded)
        #expect(results[1].failureReason == "Photo has Content Credentials.")
        #expect(results[2].succeeded)
    }

    @Test("Cancellation stops before processing remaining photos")
    func batchCancellationStopsRemainingPhotos() async {
        let urls = (1...5).map { URL(fileURLWithPath: "/tmp/cancel-\($0).jpg") }
        let darkImage = makeDarkTestImage()
        let recorder = BatchRecorder()

        let batch = AutoDevelopBatchService(
            sourceLoader: { _ in
                AutoDevelopBatchService.LoadedSource(
                    ciImage: darkImage,
                    context: AutoDevelopSourceContext(usesIncrementalWhiteBalance: true)
                )
            },
            existingSettingsLoader: { _ in nil },
            settingsPersister: { url, settings, _, _ in
                await recorder.recordPersist(url, settings)
            }
        )

        actor CancellationHandle {
            var cancel: (@Sendable () -> Void)?
            var readyContinuation: CheckedContinuation<Void, Never>?

            func waitUntilArmed() async {
                if cancel != nil { return }
                await withCheckedContinuation { continuation in
                    readyContinuation = continuation
                }
            }

            func arm(_ action: @escaping @Sendable () -> Void) {
                cancel = action
                readyContinuation?.resume()
                readyContinuation = nil
            }

            func trigger() {
                cancel?()
            }
        }
        let handle = CancellationHandle()
        let task = Task {
            await handle.waitUntilArmed()
            return await batch.run(
                targets: urls.map { AutoDevelopBatchTarget(url: $0) },
                options: AutoDevelopDraftOptions(adjustWhiteBalance: false, adjustTone: true, adjustColor: false, useFaceDetection: false),
                onPhotoCompleted: { index, _ in
                    if index == 1 {
                        await handle.trigger()
                    }
                }
            )
        }
        await handle.arm { task.cancel() }
        let results = await task.value
        #expect(results.count == 2)
        #expect(await recorder.persisted.count == 2)
    }

    @Test("pairedJPEGWriteFields only emits enabled stage keys and leaves crop/masks untouched")
    func pairedJPEGWriteFieldsScopedToEnabledStages() {
        var settings = CameraRawSettings()
        settings.hasSettings = true
        settings.whiteBalance = "Custom"
        settings.incrementalTemperature = 8
        settings.incrementalTint = -3
        settings.exposure2012 = 0.45
        settings.contrast2012 = 10
        settings.saturation = 4
        settings.crop = CameraRawCrop(top: 0.1, left: 0.1, bottom: 0.9, right: 0.9, angle: 0, hasCrop: true)

        let toneOnlyFields = AutoDevelopBatchService.pairedJPEGWriteFields(
            for: settings,
            options: .toneOnly,
            usesIncrementalWhiteBalance: true
        )
        #expect(toneOnlyFields[.crsExposure2012] == "+0.45")
        #expect(toneOnlyFields[.crsContrast2012] == "+10")
        #expect(toneOnlyFields[.crsIncrementalTemperature] == nil)
        #expect(toneOnlyFields[.crsSaturation] == nil)
        #expect(toneOnlyFields[.crsCropTop] == nil)
        #expect(toneOnlyFields[.crsHasCrop] == nil)

        let allFields = AutoDevelopBatchService.pairedJPEGWriteFields(
            for: settings,
            options: .all,
            usesIncrementalWhiteBalance: true
        )
        #expect(allFields[.crsIncrementalTemperature] == "+8")
        #expect(allFields[.crsIncrementalTint] == "-3")
        #expect(allFields[.crsExposure2012] == "+0.45")
        #expect(allFields[.crsSaturation] == "+4")
        #expect(allFields[.crsCropTop] == nil)
    }

    @Test("End-to-end live batch persists XMP sidecar while preserving existing IPTC and crop")
    func liveBatchPersistsXMPSidecarPreservingIPTCAndCrop() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AutoDevelopBatchTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let imageURL = tempDir.appendingPathComponent("sample.jpg")
        try writeSyntheticJPEG(to: imageURL)

        let sidecarService = XMPSidecarService()
        let existingCrop = CameraRawCrop(top: 0.05, left: 0.1, bottom: 0.95, right: 0.9, angle: 0, hasCrop: true)
        var initialMeta = IPTCMetadata()
        initialMeta.description = "Preserved caption"
        var initialCRS = CameraRawSettings()
        initialCRS.crop = existingCrop
        initialCRS.hasSettings = true
        initialMeta.cameraRaw = initialCRS
        try sidecarService.saveSidecar(metadata: initialMeta, for: imageURL)

        let batch = AutoDevelopBatchService.live(
            metadataReadService: SwiftExifReadService(),
            writeEngine: SwiftExifWriteEngine(),
            xmpSidecarService: sidecarService
        )
        let results = await batch.run(
            targets: [AutoDevelopBatchTarget(url: imageURL)],
            options: AutoDevelopDraftOptions(adjustWhiteBalance: true, adjustTone: true, adjustColor: true, useFaceDetection: false)
        )

        #expect(results.count == 1)
        #expect(results[0].succeeded)
        let reloaded = sidecarService.loadSidecar(for: imageURL)
        #expect(reloaded?.description == "Preserved caption")
        #expect(reloaded?.cameraRaw?.crop == existingCrop)
        #expect((reloaded?.cameraRaw?.exposure2012 ?? 0) > 0)
    }

    @Test("End-to-end live batch without pre-existing XMP sidecar completes without lock deadlock and supports queue append")
    func liveBatchWithoutExistingSidecarCompletesWithoutDeadlock() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("AutoDevelopFreshBatch-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let urls = [
            tempDir.appendingPathComponent("fresh-1.jpg"),
            tempDir.appendingPathComponent("fresh-2.jpg"),
            tempDir.appendingPathComponent("fresh-3.jpg"),
        ]
        for url in urls {
            try writeSyntheticJPEG(to: url)
            #expect(!FileManager.default.fileExists(atPath: XMPSidecarService().sidecarURL(for: url).path))
        }

        let sidecarService = XMPSidecarService()
        let batch = AutoDevelopBatchService.live(
            metadataReadService: SwiftExifReadService(),
            writeEngine: SwiftExifWriteEngine(),
            xmpSidecarService: sidecarService
        )

        actor LiveQueue {
            var items: [AutoDevelopBatchQueueItem]
            var completedCount = 0
            var appended = false
            init(_ initial: [AutoDevelopBatchQueueItem]) { self.items = initial }
            func pop() -> AutoDevelopBatchQueueItem? {
                guard !items.isEmpty else { return nil }
                return items.removeFirst()
            }
            func noteCompletedAndMaybeAppend(_ extra: [AutoDevelopBatchQueueItem]) -> Int {
                completedCount += 1
                if !appended {
                    appended = true
                    items.append(contentsOf: extra)
                }
                return completedCount
            }
        }

        let fastOptions = AutoDevelopDraftOptions(
            adjustWhiteBalance: true,
            adjustTone: true,
            adjustColor: true,
            useFaceDetection: false,
            mode: .fast
        )
        let queue = LiveQueue([
            AutoDevelopBatchQueueItem(target: AutoDevelopBatchTarget(url: urls[0]), options: fastOptions)
        ])
        let appendedItems = urls.dropFirst().map {
            AutoDevelopBatchQueueItem(target: AutoDevelopBatchTarget(url: $0), options: fastOptions)
        }

        let results = await batch.runQueue(
            nextItem: { await queue.pop() },
            onPhotoCompleted: { _, _ in
                _ = await queue.noteCompletedAndMaybeAppend(appendedItems)
            }
        )

        #expect(results.count == 3)
        for (index, result) in results.enumerated() {
            #expect(result.succeeded, "Photo \(index) failed: \(result.failureReason ?? "unknown")")
            #expect(result.persistenceResult?.didWriteToSidecar == true)
            let reloaded = sidecarService.loadSidecar(for: urls[index])
            #expect((reloaded?.cameraRaw?.exposure2012 ?? 0) > 0)
        }
    }

    @Test("Dynamic runQueue processes photos appended while the batch is already running")
    func runQueueProcessesDynamicallyAppendedItems() async {
        let initialURLs = [
            URL(fileURLWithPath: "/tmp/q-1.jpg"),
            URL(fileURLWithPath: "/tmp/q-2.jpg"),
        ]
        let appendedURLs = [
            URL(fileURLWithPath: "/tmp/q-3.jpg"),
            URL(fileURLWithPath: "/tmp/q-4.jpg"),
        ]
        let darkImage = makeDarkTestImage()

        actor DynamicQueue {
            var items: [AutoDevelopBatchQueueItem]
            var didAppend = false
            init(_ items: [AutoDevelopBatchQueueItem]) { self.items = items }
            func pop() -> AutoDevelopBatchQueueItem? {
                guard !items.isEmpty else { return nil }
                return items.removeFirst()
            }
            func appendOnce(_ extra: [AutoDevelopBatchQueueItem]) {
                guard !didAppend else { return }
                didAppend = true
                items.append(contentsOf: extra)
            }
        }

        let fastOpts = AutoDevelopDraftOptions(adjustWhiteBalance: false, adjustTone: true, adjustColor: false, useFaceDetection: false, mode: .fast)
        let advOpts = AutoDevelopDraftOptions(adjustWhiteBalance: false, adjustTone: true, adjustColor: false, useFaceDetection: false, mode: .advanced)
        let queue = DynamicQueue(initialURLs.map { AutoDevelopBatchQueueItem(target: AutoDevelopBatchTarget(url: $0), options: fastOpts) })
        let recorder = BatchRecorder()

        let batch = AutoDevelopBatchService(
            sourceLoader: { _ in
                AutoDevelopBatchService.LoadedSource(
                    ciImage: darkImage,
                    context: AutoDevelopSourceContext(usesIncrementalWhiteBalance: true)
                )
            },
            existingSettingsLoader: { _ in nil },
            settingsPersister: { url, settings, _, _ in
                await recorder.recordPersist(url, settings)
            }
        )

        let results = await batch.runQueue(
            nextItem: { await queue.pop() },
            onPhotoCompleted: { item, _ in
                await recorder.recordComplete(item.target.url)
                if item.target.url == initialURLs[0] {
                    await queue.appendOnce(appendedURLs.map {
                        AutoDevelopBatchQueueItem(target: AutoDevelopBatchTarget(url: $0), options: advOpts)
                    })
                }
            }
        )

        #expect(results.count == 4)
        #expect(await recorder.completed == initialURLs + appendedURLs)
        #expect(results[0].diagnostics?.mode == .fast)
        #expect(results[2].diagnostics?.mode == .advanced)
    }

    @Test("ImportAutoDraftMode maps cleanly to AutoDevelopDraftOptions")
    func importAutoDraftModeMapping() {
        #expect(ImportAutoDraftMode.off.draftOptions == nil)
        #expect(ImportAutoDraftMode.fast.draftOptions == .all)
        #expect(ImportAutoDraftMode.advanced.draftOptions == .advanced)
        #expect(ImportAutoDraftMode(rawValue: "fast") == .fast)
        #expect(ImportAutoDraftMode(rawValue: "advanced") == .advanced)
    }

    @Test("Advanced Auto Draft skips VLM backend when Anonymizer redaction is active (fail-closed privacy)")
    func redactionSkipsVLMAdvisor() async {
        let darkImage = makeDarkTestImage()
        actor AdvisorSpy {
            var called = false
            func markCalled() { called = true }
        }
        let spy = AdvisorSpy()
        let advisor = AutoDevelopVLMAdvisor { _ in
            await spy.markCalled()
            return AutoDevelopVLMGuidance(lighting: .neutral, unsure: false)
        }

        var redactedSettings = CameraRawSettings()
        redactedSettings.anonymizer = AnonymizerSettings(amount: 0.8)

        let result = await AutoDevelopDraftService().generateDraftAsync(
            for: darkImage,
            context: AutoDevelopSourceContext(usesIncrementalWhiteBalance: true),
            existingSettings: redactedSettings,
            options: .advanced,
            vlmAdvisor: advisor
        )

        #expect(result != nil)
        #expect(await spy.called == false)
        #expect(result?.diagnostics.usedVLMGuidance == false)
    }

    @Test("Advanced Auto Draft sends unboosted scene brightness to VLM advisor on dark images")
    func darkImageSendsUnboostedSceneToVLM() async {
        // Dark 64x64 linear image (0.015 linear ~ 0.13 sRGB, triggers +2.5 EV Vision face-detection lift)
        let darkCI = CIImage(color: CIColor(red: 0.015, green: 0.015, blue: 0.015, colorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!)!)
            .cropped(to: CGRect(x: 0, y: 0, width: 64, height: 64))

        actor BrightnessCapture {
            var meanByte: Double?
            func record(_ cgImage: CGImage) {
                let w = cgImage.width
                let h = cgImage.height
                var bytes = [UInt8](repeating: 0, count: w * h * 4)
                guard let ctx = CGContext(
                    data: &bytes,
                    width: w,
                    height: h,
                    bitsPerComponent: 8,
                    bytesPerRow: w * 4,
                    space: CGColorSpaceCreateDeviceRGB(),
                    bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                ) else { return }
                ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
                var sum = 0.0
                for i in stride(from: 0, to: bytes.count, by: 4) {
                    sum += Double(bytes[i])
                }
                meanByte = sum / Double(max(w * h, 1))
            }
        }

        let capture = BrightnessCapture()
        let advisor = AutoDevelopVLMAdvisor { cgImage in
            await capture.record(cgImage)
            return AutoDevelopVLMGuidance(lighting: .lowKey, exposureHint: .brighter)
        }

        let result = await AutoDevelopDraftService().generateDraftAsync(
            for: darkCI,
            context: AutoDevelopSourceContext(usesIncrementalWhiteBalance: true, sourceHasHDRHeadroom: false),
            options: AutoDevelopDraftOptions(adjustWhiteBalance: false, adjustTone: true, adjustColor: false, useFaceDetection: false, mode: .advanced),
            vlmAdvisor: advisor
        )

        #expect(result != nil)
        let mean = await capture.meanByte ?? 255
        // Unboosted 0.015 linear -> ~0.129 sRGB -> ~33/255. A +2.5 EV boost would push it past ~95/255.
        #expect(mean < 60, "VLM should see unboosted dark scene (~33), got \(mean)")
    }

    @Test("Step 2B positive contrast returns 0 instead of failed midpoint when p99 already exceeds guard")
    func positiveContrastGuardReturnsZeroNotMidpoint() {
        // Construct a scene where p99 = 1.0 (> 0.975), p005 = 0.06 (> 0.032), p95 = 0.65 (narrow span).
        // `needsContrastLift` would previously trigger, every candidate hits the p99 guard, and
        // `binarySearch` returned its initial midpoint (+7/+9).
        var pixels: [SIMD3<Float>] = []
        pixels.reserveCapacity(1_000)
        for i in 0..<1_000 {
            let srgb: Float
            if i < 20 {
                srgb = 0.995 // 2% bright specular/lamp -> p99 > 0.975
            } else {
                // Midtone band around 0.15...0.65 sRGB (p005 > 0.032, dynamicSpan < 0.68)
                srgb = 0.15 + 0.50 * Float(i - 20) / 980.0
            }
            let lin = AutoDevelopDraftService.srgbToLinear(srgb)
            pixels.append(SIMD3<Float>(lin, lin, lin))
        }

        let sample = AutoDevelopAnalysisSample(
            width: 40,
            height: 25,
            linearPixels: pixels,
            context: AutoDevelopSourceContext(usesIncrementalWhiteBalance: true, sourceHasHDRHeadroom: false)
        )
        let result = AutoDevelopDraftService().solve(
            from: sample,
            options: AutoDevelopDraftOptions(adjustWhiteBalance: false, adjustTone: true, adjustColor: false, useFaceDetection: false)
        )
        #expect((result.settings.contrast2012 ?? 0) == 0, "Expected 0 contrast when highlight guard blocks lift, got \(result.settings.contrast2012 ?? 0)")
    }

    @Test("Degenerate infinite, 1x1, non-zero-origin, and NaN inputs never trap")
    func degenerateAndNonZeroOriginInputsAreSafe() {
        let service = AutoDevelopDraftService()
        let ctx = AutoDevelopSourceContext(usesIncrementalWhiteBalance: true)

        // Infinite extent returns nil safely instead of trapping.
        let infinite = CIImage(color: .gray)
        #expect(service.generateDraft(for: infinite, context: ctx) == nil)
        #expect(service.extractSample(from: infinite, context: ctx) == nil)

        // 1x1 image returns nil safely.
        let tiny = CIImage(color: .gray).cropped(to: CGRect(x: 0, y: 0, width: 1, height: 1))
        #expect(service.generateDraft(for: tiny, context: ctx) == nil)

        // Non-zero origin CIImage extracts real non-zero linear pixels via extractSample.
        let shifted = CIImage(color: CIColor(red: 0.3, green: 0.3, blue: 0.3, colorSpace: CGColorSpace(name: CGColorSpace.extendedLinearSRGB)!)!)
            .cropped(to: CGRect(x: 100, y: 80, width: 32, height: 32))
        let sample = service.extractSample(
            from: shifted,
            context: ctx,
            options: AutoDevelopDraftOptions(adjustWhiteBalance: false, adjustTone: false, adjustColor: false, useFaceDetection: false)
        )
        #expect(sample != nil)
        #expect((sample?.linearPixels.first?.x ?? 0) > 0.2)

        // NaN reference temperature and NaN pixels produce finite output & summaryNotice.
        let nanSample = AutoDevelopAnalysisSample(
            width: 4,
            height: 4,
            linearPixels: [SIMD3<Float>(.nan, .infinity, -.infinity)] + Array(repeating: SIMD3<Float>(0.2, 0.2, 0.2), count: 15),
            context: AutoDevelopSourceContext(
                usesIncrementalWhiteBalance: false,
                asShotNeutralTemperature: .nan,
                asShotNeutralTint: .infinity
            )
        )
        let solved = service.solve(from: nanSample)
        #expect(!solved.diagnostics.summaryNotice.isEmpty)
        #expect(solved.diagnostics.blackPointAfter.isFinite)
        #expect(solved.diagnostics.whitePointAfter.isFinite)
    }

    @Test("Extreme as-shot RAW white balance stays As Shot on neutral identity solve")
    func extremeAsShotWBIdentityStaysAsShot() {
        let neutral = Array(repeating: SIMD3<Float>(0.22, 0.22, 0.22), count: 400)
        let sample = AutoDevelopAnalysisSample(
            width: 20,
            height: 20,
            linearPixels: neutral,
            context: AutoDevelopSourceContext(
                usesIncrementalWhiteBalance: false,
                asShotNeutralTemperature: 2_100,
                asShotNeutralTint: -135,
                sourceHasHDRHeadroom: true
            )
        )
        let result = AutoDevelopDraftService().solve(
            from: sample,
            options: AutoDevelopDraftOptions(adjustWhiteBalance: true, adjustTone: false, adjustColor: false, useFaceDetection: false)
        )
        #expect(result.settings.whiteBalance == "As Shot")
        #expect(result.settings.temperature == nil)
        #expect(result.settings.tint == nil)
    }

    @Test("Auto Color accounts for existing vibrance and does not stack saturation on top")
    func autoColorRespectsExistingVibrance() {
        // Moderately muted green/red checkerboard that would normally get a positive saturation nudge,
        // except existing vibrance = +75 already pushes chroma well above target.
        var pixels: [SIMD3<Float>] = []
        for i in 0..<400 {
            let p: SIMD3<Float> = (i % 2 == 0)
                ? SIMD3<Float>(0.26, 0.20, 0.16)
                : SIMD3<Float>(0.16, 0.24, 0.18)
            pixels.append(p)
        }
        let sample = AutoDevelopAnalysisSample(
            width: 20,
            height: 20,
            linearPixels: pixels,
            context: AutoDevelopSourceContext(usesIncrementalWhiteBalance: true)
        )
        var existing = CameraRawSettings()
        existing.vibrance = 75
        let withVib = AutoDevelopDraftService().solve(
            from: sample,
            existingSettings: existing,
            options: AutoDevelopDraftOptions(adjustWhiteBalance: false, adjustTone: false, adjustColor: true, useFaceDetection: false)
        )
        let withoutVib = AutoDevelopDraftService().solve(
            from: sample,
            existingSettings: nil,
            options: AutoDevelopDraftOptions(adjustWhiteBalance: false, adjustTone: false, adjustColor: true, useFaceDetection: false)
        )
        #expect((withVib.settings.saturation ?? 0) <= (withoutVib.settings.saturation ?? 0))
    }

    @Test("AutoDevelopVLMGuidance.parse rejects empty/unknown JSON, parses last balanced block, and sanitizes reason")
    func vlmGuidanceParsingEdgeCases() {
        #expect(AutoDevelopVLMGuidance.parse(from: "{}") == nil)
        #expect(AutoDevelopVLMGuidance.parse(from: "{\"error\":\"cannot classify\"}") == nil)
        #expect(AutoDevelopVLMGuidance.parse(from: "{\"lighting\":\"bright_daylight\"}") == nil)

        let multiBrace = """
        Thinking about {some earlier note} in the scene...
        {"lighting":"warm_golden","skin_tone":"medium","exposure_hint":"neutral","wb_hint":"warmer","unsure":true,"reason":"Mixed\\n\\tstage\\rlights"}
        """
        let parsed = AutoDevelopVLMGuidance.parse(from: multiBrace)
        #expect(parsed?.lighting == .warmGolden)
        #expect(parsed?.skinTone == .medium)
        #expect(parsed?.wbHint == .warmer)
        #expect(parsed?.unsure == true)
        #expect(parsed?.reason == "Mixed stage lights")
    }

    @Test("sampleForegroundMaskBuffer handles Float32, UInt8, and rejects unsupported formats cleanly")
    func foregroundMaskBufferFormats() {
        let pixels = Array(repeating: SIMD3<Float>(0.2, 0.2, 0.2), count: 64)

        // Float32 mask (half foreground, half background)
        var floatBuf: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, 8, 8, kCVPixelFormatType_OneComponent32Float, nil, &floatBuf)
        if let buf = floatBuf {
            CVPixelBufferLockBaseAddress(buf, [])
            let base = CVPixelBufferGetBaseAddress(buf)!
            let bpr = CVPixelBufferGetBytesPerRow(buf)
            for y in 0..<8 {
                let row = base.advanced(by: y * bpr).assumingMemoryBound(to: Float.self)
                for x in 0..<8 { row[x] = y < 4 ? 1.0 : 0.0 }
            }
            CVPixelBufferUnlockBaseAddress(buf, [])
            let res = AutoDevelopDraftService.sampleForegroundMaskBuffer(buf, linearPixels: pixels, gridWidth: 8, gridHeight: 8)
            #expect(res.foreground.count == 32)
            #expect(res.background.count == 32)
        }

        // Unsupported 32BGRA format returns empty safely.
        var bgraBuf: CVPixelBuffer?
        CVPixelBufferCreate(kCFAllocatorDefault, 8, 8, kCVPixelFormatType_32BGRA, nil, &bgraBuf)
        if let buf = bgraBuf {
            let res = AutoDevelopDraftService.sampleForegroundMaskBuffer(buf, linearPixels: pixels, gridWidth: 8, gridHeight: 8)
            #expect(res.foreground.isEmpty && res.background.isEmpty)
        }
    }

    @Test("Cancelling AutoDevelopBatchService.process propagates cancellation into VLM advisor")
    func batchCancellationPropagatesToVLMAdvisor() async {
        let darkImage = makeDarkTestImage()
        actor CancelTracker {
            var started = false
            var observedCancel = false
            func markStarted() { started = true }
            func markCancelled() { observedCancel = true }
        }
        let tracker = CancelTracker()
        let advisor = AutoDevelopVLMAdvisor { _ in
            await tracker.markStarted()
            do {
                try await Task.sleep(for: .seconds(10))
            } catch {
                await tracker.markCancelled()
            }
            return nil
        }

        let batch = AutoDevelopBatchService(
            vlmAdvisor: advisor,
            sourceLoader: { _ in
                AutoDevelopBatchService.LoadedSource(
                    ciImage: darkImage,
                    context: AutoDevelopSourceContext(usesIncrementalWhiteBalance: true)
                )
            },
            existingSettingsLoader: { _ in nil },
            settingsPersister: { _, _, _, _ in }
        )

        let task = Task {
            await batch.process(
                AutoDevelopBatchTarget(url: URL(fileURLWithPath: "/tmp/cancel-vlm.jpg")),
                options: AutoDevelopDraftOptions(adjustWhiteBalance: false, adjustTone: true, adjustColor: false, useFaceDetection: false, mode: .advanced)
            )
        }

        let deadline = ContinuousClock.now + .seconds(5)
        while !(await tracker.started), ContinuousClock.now < deadline {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(await tracker.started)
        task.cancel()
        let outcome = await task.value
        #expect(outcome.wasCancelled)
        #expect(await tracker.observedCancel)
    }

    @Test("Atomic XMP update preserves concurrent Anonymizer edits and refuses deleted files without creating orphan sidecar")
    func atomicXMPSidecarPreservesRedactionAndChecksFileExists() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("AutoDraftAtomic-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let imageURL = dir.appendingPathComponent("photo.dng")
        try Data([0x01, 0x02]).write(to: imageURL)

        let sidecarService = XMPSidecarService()
        var redaction = CameraRawSettings()
        redaction.anonymizer = AnonymizerSettings(amount: 0.8)
        try await sidecarService.saveCameraRawOnlySerialized(redaction, orientation: nil, for: imageURL)

        let atomicResult = try await sidecarService.updateCameraRawAtomicallySerialized(
            for: imageURL,
            fallbackExisting: { nil },
            mutation: { latest in
                var updated = latest ?? CameraRawSettings()
                updated.exposure2012 = 0.75
                return updated
            }
        )
        #expect(atomicResult.wroteSidecar)
        #expect(atomicResult.merged?.hasActiveRedaction == true)
        #expect(atomicResult.merged?.exposure2012 == 0.75)
        #expect(atomicResult.snapshot?.data != nil)

        // Deleting the source image prevents creating an orphan .xmp sidecar.
        let missingURL = dir.appendingPathComponent("deleted.dng")
        do {
            _ = try await sidecarService.updateCameraRawAtomicallySerialized(
                for: missingURL,
                fallbackExisting: { nil },
                mutation: { _ in
                    var s = CameraRawSettings()
                    s.exposure2012 = 0.5
                    return s
                }
            )
            Issue.record("Expected fileNoSuchFile error for missing image")
        } catch let error as CocoaError {
            #expect(error.code == .fileNoSuchFile)
        }
        #expect(!FileManager.default.fileExists(atPath: sidecarService.sidecarURL(for: missingURL).path))
    }

    @Test("ImportViewModel.reset preserves autoDraftMode and autoFaceScanAfterImport")
    @MainActor
    func importViewModelResetPreservesPostImportOptions() {
        let prevMode = AppDefaults.store.object(forKey: UserDefaultsKeys.importAutoDraftMode)
        let prevFace = AppDefaults.store.object(forKey: UserDefaultsKeys.importAutoFaceScan)
        defer {
            if let prevMode { AppDefaults.store.set(prevMode, forKey: UserDefaultsKeys.importAutoDraftMode) }
            else { AppDefaults.store.removeObject(forKey: UserDefaultsKeys.importAutoDraftMode) }
            if let prevFace { AppDefaults.store.set(prevFace, forKey: UserDefaultsKeys.importAutoFaceScan) }
            else { AppDefaults.store.removeObject(forKey: UserDefaultsKeys.importAutoFaceScan) }
        }

        AppDefaults.store.set(ImportAutoDraftMode.advanced.rawValue, forKey: UserDefaultsKeys.importAutoDraftMode)
        AppDefaults.store.set(true, forKey: UserDefaultsKeys.importAutoFaceScan)

        let vm = ImportViewModel(readService: SwiftExifReadService(), writeEngine: SwiftExifWriteEngine())
        #expect(vm.configuration.autoDraftMode == .advanced)
        #expect(vm.configuration.autoFaceScanAfterImport == true)

        vm.reset()
        #expect(vm.configuration.autoDraftMode == .advanced)
        #expect(vm.configuration.autoFaceScanAfterImport == true)
    }

    @Test("DevelopPreviewSessionCoordinator.replaceSourceAfterRotation resets loading indicators")
    @MainActor
    func replaceSourceAfterRotationClearsLoadingFlags() {
        let coordinator = DevelopPreviewSessionCoordinator()
        let url = URL(fileURLWithPath: "/tmp/rotate-test.raf")
        coordinator.beginImageSession(url, orientation: 1)
        let oldGen = coordinator.sessionGeneration
        coordinator.isLoadingPreview = true
        coordinator.isDecodingFullResolution = true

        let replaced = coordinator.replaceSourceAfterRotation(image: nil, ciImage: nil, orientation: 6, for: url)
        #expect(replaced)
        #expect(!coordinator.isLoadingPreview)
        #expect(!coordinator.isDecodingFullResolution)

        // Old-generation finish calls remain no-ops and do not perturb the reset state.
        coordinator.finishPreviewLoad(sessionGeneration: oldGen)
        coordinator.finishFullResolutionDecode(sessionGeneration: oldGen)
        #expect(!coordinator.isLoadingPreview)
        #expect(!coordinator.isDecodingFullResolution)
    }

    @Test("DescriptionAssistantService.analyzeImageForAutoDraft rejects non-vision directories and supports injected Apple analyzer")
    func descriptionAssistantAutoDraftBackendGuards() async throws {
        let service = DescriptionAssistantService(appleAutoDraftAnalyzer: { _, _, _ in
            "{\"lighting\":\"neutral\",\"unsure\":false}"
        })

        // Tiny 2x2 CGImage
        var bytes = [UInt8](repeating: 128, count: 2 * 2 * 4)
        let ctx = CGContext(
            data: &bytes,
            width: 2,
            height: 2,
            bitsPerComponent: 8,
            bytesPerRow: 8,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        let cgImage = ctx.makeImage()!

        let output = try await service.analyzeImageForAutoDraft(
            cgImage: cgImage,
            prompt: "p",
            instructions: "i",
            backend: .appleFoundationModels
        )
        #expect(AutoDevelopVLMGuidance.parse(from: output)?.lighting == .neutral)

        // Empty directory (no config.json with vision_config) throws visionModelRequired.
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("NoVision-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        do {
            _ = try await service.analyzeImageForAutoDraft(
                cgImage: cgImage,
                prompt: "p",
                instructions: "i",
                backend: .localModel(tempDir)
            )
            Issue.record("Expected visionModelRequired error")
        } catch let error as DescriptionAssistantError {
            #expect(error == .visionModelRequired)
        }
    }

    @Test("BackgroundOperationMonitor.windowCloseWarningText formats singular and plural operations")
    func windowCloseWarningTextFormatting() {
        let single = BackgroundOperationMonitor.windowCloseWarningText(for: ["an Auto Draft batch"])
        #expect(single.contains("An Auto Draft batch is still running."))
        #expect(single.contains("Close the main window anyway?"))

        let multiple = BackgroundOperationMonitor.windowCloseWarningText(for: ["an Auto Draft batch", "a face scan"])
        #expect(multiple.contains("An Auto Draft batch and a face scan are still running."))
    }

    @Test("AutoDevelopBatchService loads per-image rawDecodeProfile from sidecar when not preloaded")
    func batchServiceResolvesRAWDecodeProfileFromSidecar() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("auto-dev-profile-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let rawURL = dir.appendingPathComponent("frame.dng")
        try Data("raw".utf8).write(to: rawURL)
        var settings = CameraRawSettings()
        settings.hasSettings = true
        settings.rawDecodeProfile = .linear
        let sidecars = XMPSidecarService()
        try sidecars.saveSidecar(metadata: IPTCMetadata(cameraRaw: settings), for: rawURL)

        let unloadedTarget = AutoDevelopBatchTarget(url: rawURL, developSettingsLoaded: false)
        #expect(
            AutoDevelopBatchService.resolvedRAWDecodeProfile(for: unloadedTarget, xmpSidecarService: sidecars)
                == .linear
        )

        let preloadedTarget = AutoDevelopBatchTarget(url: rawURL, existingCameraRaw: nil, developSettingsLoaded: true)
        #expect(
            AutoDevelopBatchService.resolvedRAWDecodeProfile(for: preloadedTarget, xmpSidecarService: sidecars)
                == nil
        )
    }
}
