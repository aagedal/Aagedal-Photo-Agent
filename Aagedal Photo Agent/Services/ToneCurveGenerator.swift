import Foundation

/// Generates a 1D lookup table (4096 entries) combining all tonal operations
/// (Exposure, Contrast, Blacks, Shadows, Highlights, Whites) into a single array.
/// Both the Metal compute shader (preview) and CIFilter export path use this LUT data,
/// ensuring preview-final consistency with ACR-calibrated tone curves.
///
/// Coefficients calibrated against Adobe Camera Raw Process Version 2012 using
/// the calibration pipeline in calibration/.
nonisolated struct ToneCurveGenerator: Sendable {
    static let lutSize = 4096
    static let domainMin: Float = -0.5   // Handle negative from color matrix overshoot
    static let domainMax: Float = 8.0    // HDR headroom (~1600 nits / +3 EV at 203-nit SDR ref)

    /// Generates a 1D LUT from CameraRawSettings.
    /// Maps input values in [domainMin, domainMax] to output values.
    /// Operations applied in order: Exposure, Contrast, Blacks, Shadows, Highlights, Whites.
    static func generateLUT(settings: CameraRawSettings?, includeOutputToneMap: Bool = false) -> [Float] {
        let range = domainMax - domainMin

        let ev = Float(settings?.exposure2012 ?? 0)
        let contrast = Float(settings?.contrast2012 ?? 0) / 100.0
        let blacks = Float(settings?.blacks2012 ?? 0) / 100.0
        let shadows = Float(settings?.shadows2012 ?? 0) / 100.0
        let highlights = Float(settings?.highlights2012 ?? 0) / 100.0
        let whites = Float(settings?.whites2012 ?? 0) / 100.0
        let isHDR = (settings?.hdrEditMode ?? 0) == 1

        var lut = [Float](repeating: 0, count: lutSize)

        for i in 0..<lutSize {
            let t = Float(i) / Float(lutSize - 1)
            var x = domainMin + t * range

            // 1. Exposure: linear scene-referred scaling (`x * exp2(ev)`).
            //    Positive-EV highlight compression is deliberately deferred to the final
            //    post-layer output transform (`applyExposureHighlightShoulder` / Metal
            //    `applyFinalOutputTransform`) so downstream local masks can pull globally
            //    raised highlights (e.g. a bright moon) back down with full detail intact.
            x *= exp2f(ev)

            // 2. Contrast: parametric sigmoid centered at 0.5.
            //    ACR: 0.5 + (x-0.5) * gain where gain peaks at midtones, falls at extremes.
            if abs(contrast) > 0.001 {
                let centered = x - 0.5
                let falloff = min(4.0 * centered * centered, 1.0)
                let gain = 1.0 + contrast * 0.7 * (1.0 - falloff)
                x = 0.5 + centered * max(gain, 0.1)
            }

            // 3. Blacks: tapered shadow-region adjustment in sqrt-space.
            //    Working in sqrt-space gives perceptually uniform deltas across the
            //    shadow region (a constant sqrt-space delta produces uniform sRGB change).
            //    Negative blacks have a wider reach than positive (ACR crushes blacks
            //    across a broader range, extending to ~sRGB 0.50).
            if abs(blacks) > 0.001 {
                let px = sqrtf(max(Float(0), x))
                let boundary: Float = blacks < 0 ? 0.50 : 0.35
                let amplitude: Float = blacks < 0 ? 0.14 : 0.10
                let shadowRegion = max(Float(0), 1.0 - px / boundary)
                let delta = blacks * amplitude * shadowRegion
                let pxNew = max(Float(0), px + delta)
                x = pxNew * pxNew
            }

            // 4. Shadows: Gaussian-weighted lift in sqrt-space.
            //    Center at sqrt(~0.02) ≈ 0.15 targets the sRGB 0.05-0.15 range
            //    where ACR's shadow adjustment peaks.
            if abs(shadows) > 0.001 {
                let px = sqrtf(max(Float(0), x))
                let center: Float = 0.15
                let width: Float = 0.15
                let dist = (px - center) / width
                let delta = shadows * 0.08 * expf(-0.5 * dist * dist)
                let pxNew = max(Float(0), px + delta)
                x = pxNew * pxNew
            }

            // 5. Highlights: one-sided ramp that only affects upper tones.
            //    ACR highlights leave shadows/blacks untouched — the adjustment ramps in
            //    smoothly from a knee point and peaks in the bright range. Uses a smooth
            //    ramp (cubic ease-in) starting at linear ~0.15 (sRGB ~0.42), peaking
            //    around linear 0.60-0.80. No effect below the knee.
            if abs(highlights) > 0.001 {
                let knee: Float = 0.15
                if x > 1.0 && highlights < 0 {
                    // Preserve proportional highlight recovery above 1.0 now that positive-EV
                    // highlight rolloff runs after all layers. Continuous with x = 1.0
                    // (where weight = 0.7 → 0.30 * 0.7 = 0.21) and strictly monotonic.
                    x += highlights * 0.21 * x
                } else if x > knee {
                    let t = min((x - knee) / 0.85, 1.0) // 0 at knee, 1 at linear 1.0
                    // Bell-shaped weight: ramps up from knee, peaks ~0.6, tapers at top
                    let weight = t * t * (3.0 - 2.0 * t) * (1.0 - t * t * 0.3)
                    x += highlights * 0.30 * weight
                }
            }

            // 6. Whites: adjusts the upper tone range (sRGB ~75-100%).
            //    Positive: lifts the entire 75-100% range (not just the peak).
            //    Negative: compresses highlights toward ~75% without inverting —
            //    the brightest values stay brightest, maintaining contrast.
            //    Uses a smooth ramp from linear 0.45 (sRGB ~0.70).
            if abs(whites) > 0.001 {
                let knee: Float = 0.45
                if x > knee {
                    let t = (x - knee) / (1.0 - knee) // 0 at knee, 1 at linear 1.0
                    let tClamped = min(t, 2.0) // allow some HDR headroom
                    if whites > 0 {
                        // Positive: smoothstep ramp peaking at t=1, clamped so super-white
                        // values keep the full lift (prevents non-monotonic LUT reversal).
                        let tSat = min(tClamped, 1.0)
                        let weight = tSat * tSat * (3.0 - 2.0 * tSat) // smoothstep
                        x += whites * 1.2 * weight
                    } else {
                        // Negative: compress toward knee, preserving order.
                        // At t=1 (brightest), pull down most. At t=0 (knee), no change.
                        // Use sqrt taper so mid-highlights compress more evenly.
                        let pull = sqrtf(tClamped) * 0.25
                        x -= abs(whites) * pull * (1.0 - knee)
                    }
                }
            }

            // Compatibility path for the global-only Core Image fallback. The real Metal
            // renderer leaves these out and performs them after its full layer chain.
            if includeOutputToneMap {
                if ev > 0.001 {
                    x = applyExposureHighlightShoulder(x, positiveEV: ev, isHDR: isHDR)
                }
                if !isHDR && settings?.sourceHasHDRHeadroom == true {
                    x = sdrOutputToneMap(x)
                }
            }

            lut[i] = x
        }

        return lut
    }

    /// Returns true if no tonal adjustments are active (LUT would be identity).
    static func isIdentity(settings: CameraRawSettings?) -> Bool {
        guard let s = settings else { return true }
        let hasExposureAdjustment = s.exposure2012.map { abs($0) >= 0.0001 } ?? false
        return !hasExposureAdjustment
            && (s.contrast2012 ?? 0) == 0
            && (s.highlights2012 ?? 0) == 0
            && (s.shadows2012 ?? 0) == 0
            && (s.whites2012 ?? 0) == 0
            && (s.blacks2012 ?? 0) == 0
            && (s.toneCurve?.isEmpty ?? true)
    }

    /// Positive-EV highlight compression shoulder applied in the final post-layer output
    /// transform (and global-only CI fallback). Keeping this after all layers lets a downstream
    /// local mask recover globally boosted highlights without crushing their dynamic range first.
    static func applyExposureHighlightShoulder(_ x: Float, positiveEV: Float, isHDR: Bool) -> Float {
        guard positiveEV > 0.001 else { return x }
        if isHDR {
            let threshold: Float = 2.0
            let strength: Float = 1.0 / (domainMax - threshold)
            let overshoot = max(Float(0), x - threshold)
            guard overshoot > 0 else { return x }
            return threshold + overshoot / (1.0 + overshoot * strength)
        } else {
            let threshold: Float = 0.7
            let strength: Float = 1.0 + positiveEV * 0.45
            let overshoot = max(Float(0), x - threshold)
            guard overshoot > 0 else { return x }
            return threshold + overshoot / (1.0 + overshoot * strength)
        }
    }

    /// Final display transform for scene-referred sources edited in SDR mode.
    ///
    /// This deliberately does not participate in the adjustment LUT: it must run after every
    /// develop layer so a later local layer can pull globally-raised highlights back below the
    /// display shoulder. The Metal shader contains the same small closed-form function.
    static func sdrOutputToneMap(_ x: Float) -> Float {
        guard x > 0.7 else { return x }
        let t = min((x - 0.7) / 0.9, 1.0)
        let u = t - 1.0
        return 1.0 + 0.3 * u * u * u
    }

    /// Generates per-channel LUTs (R, G, B), each 4096 entries.
    /// Applies slider-based tonal operations first, then composes custom curve on top.
    static func generatePerChannelLUT(settings: CameraRawSettings?, includeOutputToneMap: Bool = false) -> (r: [Float], g: [Float], b: [Float]) {
        let baseLUT = generateLUT(settings: settings, includeOutputToneMap: includeOutputToneMap)
        let curve = settings?.toneCurve

        // Apply master curve, then per-channel curves
        let masterPoints = curve?.master
        let rPoints = curve?.red
        let gPoints = curve?.green
        let bPoints = curve?.blue

        let hasMaster = !(masterPoints?.isIdentityToneCurve ?? true)
        let hasR = !(rPoints?.isIdentityToneCurve ?? true)
        let hasG = !(gPoints?.isIdentityToneCurve ?? true)
        let hasB = !(bPoints?.isIdentityToneCurve ?? true)

        if !hasMaster && !hasR && !hasG && !hasB {
            // No curves — all channels identical
            return (baseLUT, baseLUT, baseLUT)
        }

        var rLUT = [Float](repeating: 0, count: lutSize)
        var gLUT = [Float](repeating: 0, count: lutSize)
        var bLUT = [Float](repeating: 0, count: lutSize)

        // Pre-compute proportional curve scaling factor for values > 1.0 in BOTH SDR and HDR
        // modes. Preserving super-white headroom through SDR curves lets downstream local masks
        // pull globally raised highlights back down without flat white clipping.
        let masterAtOne = hasMaster ? evaluateCatmullRom(masterPoints!, at: 1.0) : 1.0
        let rAtOne = hasR ? evaluateCatmullRom(rPoints!, at: masterAtOne) : masterAtOne
        let gAtOne = hasG ? evaluateCatmullRom(gPoints!, at: masterAtOne) : masterAtOne
        let bAtOne = hasB ? evaluateCatmullRom(bPoints!, at: masterAtOne) : masterAtOne
        let hdrScaleR = Float(pow(max(0, min(1, rAtOne)), 2.2))
        let hdrScaleG = Float(pow(max(0, min(1, gAtOne)), 2.2))
        let hdrScaleB = Float(pow(max(0, min(1, bAtOne)), 2.2))

        for i in 0..<lutSize {
            let val = baseLUT[i]

            // Values above 1.0: pass through with proportional curve scaling so headroom survives
            // for downstream local masks and final output rolloff.
            if val > 1.0 {
                rLUT[i] = val * hdrScaleR
                gLUT[i] = val * hdrScaleG
                bLUT[i] = val * hdrScaleB
                continue
            }

            // Preserve negatives from color matrix overshoot
            if val < 0 {
                rLUT[i] = val
                gLUT[i] = val
                bLUT[i] = val
                continue
            }

            // Convert linear light to perceptual (≈sRGB gamma) for curve application.
            // This makes the curve x-axis match perceived brightness, so the full
            // curve width maps to visible black→white rather than the raw LUT domain.
            let linear = Double(max(0, min(1, val)))
            let perceptual = pow(linear, 1.0 / 2.2)

            // Apply master curve in perceptual space
            var masterOut = hasMaster ? evaluateCatmullRom(masterPoints!, at: perceptual) : perceptual
            masterOut = max(0, min(1, masterOut))

            // Apply per-channel curves on top of master
            let rOut = hasR ? evaluateCatmullRom(rPoints!, at: masterOut) : masterOut
            let gOut = hasG ? evaluateCatmullRom(gPoints!, at: masterOut) : masterOut
            let bOut = hasB ? evaluateCatmullRom(bPoints!, at: masterOut) : masterOut

            // Convert back to linear light
            rLUT[i] = Float(pow(max(0, min(1, rOut)), 2.2))
            gLUT[i] = Float(pow(max(0, min(1, gOut)), 2.2))
            bLUT[i] = Float(pow(max(0, min(1, bOut)), 2.2))
        }

        return (rLUT, gLUT, bLUT)
    }

    /// Evaluates a monotonic cubic Hermite spline (Fritsch-Carlson) through sorted control points.
    /// Guarantees smooth curves without overshoots — the standard for photo editor tone curves.
    /// Points must be sorted by x. Endpoints are clamped.
    static func evaluateCatmullRom(_ points: [ToneCurvePoint], at x: Double) -> Double {
        let n = points.count
        guard n >= 2 else { return x }

        // Clamp to endpoint values
        if x <= points[0].x { return points[0].y }
        if x >= points[n - 1].x { return points[n - 1].y }

        // 1. Compute secants between consecutive points
        var delta = [Double](repeating: 0, count: n - 1)
        var h = [Double](repeating: 0, count: n - 1)
        for k in 0..<(n - 1) {
            h[k] = points[k + 1].x - points[k].x
            if h[k] > 0 {
                delta[k] = (points[k + 1].y - points[k].y) / h[k]
            }
        }

        // 2. Initialize tangents (centered differences, one-sided at endpoints)
        var m = [Double](repeating: 0, count: n)
        if n == 2 {
            m[0] = delta[0]
            m[1] = delta[0]
        } else {
            m[0] = delta[0]
            for k in 1..<(n - 1) {
                if delta[k - 1] * delta[k] <= 0 {
                    // Sign change or zero — set tangent to zero for monotonicity
                    m[k] = 0
                } else {
                    m[k] = (delta[k - 1] + delta[k]) * 0.5
                }
            }
            m[n - 1] = delta[n - 2]
        }

        // 3. Fritsch-Carlson monotonicity constraint
        for k in 0..<(n - 1) {
            if abs(delta[k]) < 1e-12 {
                // Flat segment — zero tangents at both ends
                m[k] = 0
                m[k + 1] = 0
            } else {
                let alpha = m[k] / delta[k]
                let beta = m[k + 1] / delta[k]
                // Restrict to circle of radius 3 for monotonicity
                let mag = alpha * alpha + beta * beta
                if mag > 9.0 {
                    let scale = 3.0 / mag.squareRoot()
                    m[k] = scale * alpha * delta[k]
                    m[k + 1] = scale * beta * delta[k]
                }
            }
        }

        // 4. Find the segment containing x and evaluate cubic Hermite
        var seg = 0
        for k in 0..<(n - 1) {
            if x < points[k + 1].x {
                seg = k
                break
            }
        }

        let segH = h[seg]
        guard segH > 0 else { return points[seg].y }
        let t = (x - points[seg].x) / segH
        let t2 = t * t
        let t3 = t2 * t

        // Cubic Hermite basis functions
        let h00 = 2 * t3 - 3 * t2 + 1
        let h10 = t3 - 2 * t2 + t
        let h01 = -2 * t3 + 3 * t2
        let h11 = t3 - t2

        return h00 * points[seg].y + h10 * segH * m[seg]
             + h01 * points[seg + 1].y + h11 * segH * m[seg + 1]
    }

    /// Samples the LUT at 5 evenly-spaced points in [0, 1] for CIToneCurve approximation.
    /// Uses linear interpolation between LUT entries for smooth sampling.
    static func sampleForToneCurve(_ lut: [Float]) -> [(x: CGFloat, y: CGFloat)] {
        let range = domainMax - domainMin

        return [Float(0.0), 0.25, 0.5, 0.75, 1.0].map { x in
            let t = (x - domainMin) / range
            let fIndex = t * Float(lutSize - 1)
            let i0 = min(max(Int(fIndex), 0), lutSize - 2)
            let i1 = i0 + 1
            let frac = fIndex - Float(i0)
            let y = lut[i0] * (1.0 - frac) + lut[i1] * frac
            return (x: CGFloat(x), y: CGFloat(y))
        }
    }
}
