import Foundation
import simd

/// Pure-Swift Bradford chromatic-adaptation matrix computation for `(temperature, tint)` white
/// balance relative to an as-shot `(reference.temperature, reference.tint)` illuminant.
///
/// Replaces synchronous `CIContext.render` (`CITemperatureAndTint`) basis-vector extraction,
/// eliminating 3–6 GPU→CPU round-trips per slider tick on MainActor and 1,161 round-trips per
/// white-balance eyedropper solve while closely matching Core Image's perceptual curve.
nonisolated enum BradfordWhiteBalance {
    // Extended linear sRGB (D65) -> CIE XYZ (column-major)
    private static let sRGBToXYZ = simd_float3x3(
        SIMD3<Float>(0.4124564, 0.2126729, 0.0193339),
        SIMD3<Float>(0.3575761, 0.7151522, 0.1191920),
        SIMD3<Float>(0.1804375, 0.0721750, 0.9503041)
    )
    private static let xyzToSRGB = sRGBToXYZ.inverse

    // CIE XYZ -> Bradford cone response LMS (column-major)
    private static let xyzToBradford = simd_float3x3(
        SIMD3<Float>( 0.8951, -0.7502,  0.0389),
        SIMD3<Float>( 0.2664,  1.7135, -0.0685),
        SIMD3<Float>(-0.1614,  0.0367,  1.0296)
    )
    private static let bradfordToXYZ = xyzToBradford.inverse

    private static let sRGBToBradford = xyzToBradford * sRGBToXYZ
    private static let bradfordToSRGB = xyzToSRGB * bradfordToXYZ

    /// Duv step per unit of tint slider, calibrated to match `CITemperatureAndTint`'s
    /// green/magenta response across [-150, +150].
    private static let duvPerTintUnit = 0.000333

    /// Computes the 3×3 linear extended-sRGB chromatic-adaptation matrix mapping scene illuminant
    /// `(temperature, tint)` to the as-shot reference `(reference.temperature, reference.tint)`.
    static func matrix(
        temperature: Double,
        tint: Double,
        reference: (temperature: Double, tint: Double)
    ) -> simd_float3x3 {
        if abs(temperature - reference.temperature) < 1e-6,
           abs(tint - reference.tint) < 1e-6 {
            return matrix_identity_float3x3
        }
        let srcXYZ = illuminantXYZ(temperature: temperature, tint: tint)
        let dstXYZ = illuminantXYZ(temperature: reference.temperature, tint: reference.tint)
        let srcLMS = xyzToBradford * srcXYZ
        let dstLMS = xyzToBradford * dstXYZ
        let safeSrc = SIMD3<Float>(
            max(srcLMS.x, 1e-5),
            max(srcLMS.y, 1e-5),
            max(srcLMS.z, 1e-5)
        )
        let gain = simd_float3x3(diagonal: dstLMS / safeSrc)
        return bradfordToSRGB * gain * sRGBToBradford
    }

    private static func illuminantXYZ(temperature: Double, tint: Double) -> SIMD3<Float> {
        let clampedTemp = max(2000.0, min(50_000.0, temperature))
        let (x0, y0) = planckianXY(clampedTemp)
        let (u0, v0) = xyToUV(x0, y0)

        let clampedTint = max(-150.0, min(150.0, tint))
        let u: Double
        let v: Double
        if abs(clampedTint) > 1e-6 {
            let dt = max(5.0, clampedTemp * 0.005)
            let du: Double
            let dv: Double
            if clampedTemp + dt <= 50_000.0 {
                let (x1, y1) = planckianXY(clampedTemp + dt)
                let (u1, v1) = xyToUV(x1, y1)
                du = u1 - u0
                dv = v1 - v0
            } else {
                let (x1, y1) = planckianXY(clampedTemp - dt)
                let (u1, v1) = xyToUV(x1, y1)
                du = u0 - u1
                dv = v0 - v1
            }
            let len = max(hypot(du, dv), 1e-9)
            let nu = -dv / len
            let nv = du / len
            // Positive Duv points toward +v (green in CIE 1960 UCS); adapting FROM a greener
            // source TO neutral shifts the rendered image toward magenta (+tint).
            let sign: Double = nv >= 0 ? 1.0 : -1.0
            let duv = clampedTint * duvPerTintUnit
            u = u0 + sign * nu * duv
            v = v0 + sign * nv * duv
        } else {
            u = u0
            v = v0
        }

        let (x, y) = uvToXY(u, v)
        let safeY = max(y, 1e-4)
        let X = x / safeY
        let Z = (1.0 - x - safeY) / safeY
        return SIMD3<Float>(Float(X), 1.0, Float(Z))
    }

    /// Kang et al. / Hernandez-Andres cubic approximation of the CIE Planckian locus (1667–50000 K).
    private static func planckianXY(_ T: Double) -> (Double, Double) {
        let t = max(1667.0, min(50_000.0, T))
        let t2 = t * t
        let t3 = t2 * t
        let x: Double
        if t <= 4000.0 {
            x = -0.2661239e9 / t3 - 0.2343589e6 / t2 + 0.8776956e3 / t + 0.179910
        } else {
            x = -3.0258469e9 / t3 + 2.1070379e6 / t2 + 0.2226347e3 / t + 0.240390
        }
        let x2 = x * x
        let x3 = x2 * x
        let y: Double
        if t <= 2222.0 {
            y = -1.1063814 * x3 - 1.34811020 * x2 + 2.18555832 * x - 0.20219683
        } else if t <= 4000.0 {
            y = -0.9549476 * x3 - 1.37418593 * x2 + 2.09137015 * x - 0.16748867
        } else {
            y = 3.0817580 * x3 - 5.87338670 * x2 + 3.75112997 * x - 0.37001483
        }
        return (x, y)
    }

    private static func xyToUV(_ x: Double, _ y: Double) -> (Double, Double) {
        let denom = max(-2.0 * x + 12.0 * y + 3.0, 1e-6)
        return (4.0 * x / denom, 6.0 * y / denom)
    }

    private static func uvToXY(_ u: Double, _ v: Double) -> (Double, Double) {
        let denom = max(2.0 * u - 8.0 * v + 4.0, 1e-6)
        return (3.0 * u / denom, 2.0 * v / denom)
    }
}
