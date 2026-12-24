//
//  ModelTransform.swift
//
//  Port of `android/app/src/main/java/world/yemyat/slicepilot/preview/ModelTransform.kt`.
//
//  Print setup's whole "pose" vocabulary lives here: the six faces of the authored bounding box,
//  the angles that put one of them on the plate, and the maths that says whether a posed part still
//  fits. The Kotlin file is the single source of truth for the same reason this one is: two callers
//  (the full-screen pose sheet and the renderer) used to keep their own copies of the angles, and one
//  of them ended up saving a model as rot=(270, 720, 630) with nobody able to see it
//  (`ModelTransform.kt:104`).
//
//  Not ported, and deliberately so: `worldMatrix(...)` (`ModelTransform.kt:173`), which exists to
//  hand a matrix to the GLES renderer through `Mat4`. That is the iOS Phase 6 surface (the Metal
//  renderer), and a Swift copy without a renderer to consume it would be dead code that still has to
//  be kept right. Everything Print setup itself calls is here.
//

import Foundation

/// A pose: mirror flags, absolute angles, and a slide on the plate.
///
/// `ModelTransform.kt:7`. Kotlin's Print setup calls this `Pose` (`PrintSetupScreen.kt:1229`,
/// `private typealias Pose = ...ModelTransform`); the port uses the real name everywhere so the two
/// platforms can be searched with one word.
public struct ModelTransform: Hashable, Sendable {
    /// An axis to rotate about or mirror across. Kotlin passes these as `Char` (`'x'`, `'y'`, `'z'`)
    /// because the UI builds a list of `("X", 'x')` pairs; an enum keeps a bad axis from compiling.
    public enum Axis: Character, CaseIterable, Sendable {
        case x = "x"
        case y = "y"
        case z = "z"
    }

    /// The six faces of the authored bounding box. "Put this face on the plate" is the question users
    /// actually ask; asking for a rotation about X/Y/Z is the engineer's version of the same question.
    /// `ModelTransform.kt:60`.
    public enum Face: String, CaseIterable, Sendable {
        case bottom
        case top
        case front
        case back
        case left
        case right

        /// Kotlin renders this as `face.name.lowercase().replaceFirstChar { uppercase }` (`FaceChip`,
        /// `PrintSetupScreen.kt:1779`) - i.e. "Bottom", "Top", ...
        public var label: String {
            rawValue.prefix(1).uppercased() + rawValue.dropFirst()
        }
    }

    public static let minScale: Float = 0.05
    public static let maxScale: Float = 10.0

    public var mirrorX: Bool = false
    public var mirrorY: Bool = false
    public var mirrorZ: Bool = false
    public var rotX: Float = 0
    public var rotY: Float = 0
    public var rotZ: Float = 0
    public var offsetX: Float = 0
    public var offsetY: Float = 0
    public var scaleX: Float = 1
    public var scaleY: Float = 1
    public var scaleZ: Float = 1

    public init(
        mirrorX: Bool = false,
        mirrorY: Bool = false,
        mirrorZ: Bool = false,
        rotX: Float = 0,
        rotY: Float = 0,
        rotZ: Float = 0,
        offsetX: Float = 0,
        offsetY: Float = 0,
        scaleX: Float = 1,
        scaleY: Float = 1,
        scaleZ: Float = 1
    ) {
        self.mirrorX = mirrorX
        self.mirrorY = mirrorY
        self.mirrorZ = mirrorZ
        self.rotX = rotX
        self.rotY = rotY
        self.rotZ = rotZ
        self.offsetX = offsetX
        self.offsetY = offsetY
        self.scaleX = Self.clampScale(scaleX)
        self.scaleY = Self.clampScale(scaleY)
        self.scaleZ = Self.clampScale(scaleZ)
    }

    public static func clampScale(_ s: Float) -> Float {
        guard s.isFinite else { return 1 }
        return min(maxScale, max(minScale, s))
    }

    public var isScaled: Bool {
        abs(scaleX - 1) > 0.001 || abs(scaleY - 1) > 0.001 || abs(scaleZ - 1) > 0.001
    }

    public var isUniformScale: Bool {
        abs(scaleX - scaleY) < 0.001 && abs(scaleY - scaleZ) < 0.001
    }

    public var scalePercentLabel: String {
        if isUniformScale {
            return "\(Int((scaleX * 100).rounded()))%"
        }
        return "\(Int((scaleX * 100).rounded()))/\(Int((scaleY * 100).rounded()))/\(Int((scaleZ * 100).rounded()))%"
    }

    public func scaledUniform(_ factor: Float) -> ModelTransform {
        let s = Self.clampScale(factor)
        var next = self
        next.scaleX = s
        next.scaleY = s
        next.scaleZ = s
        return next
    }

    public func scaled(_ axis: Axis, factor: Float) -> ModelTransform {
        let s = Self.clampScale(factor)
        var next = self
        switch axis {
        case .x: next.scaleX = s
        case .y: next.scaleY = s
        case .z: next.scaleZ = s
        }
        return next
    }

    /// Computes a uniform scale factor that fits the currently rotated bounding box inside the build
    /// volume with a small safety margin (98% of the limiting axis).
    public func fittedToPlate(
        halfX: Float, halfY: Float, halfZ: Float,
        plateW: Float, plateD: Float, plateH: Float
    ) -> ModelTransform {
        let unscaled = ModelTransform(
            mirrorX: mirrorX, mirrorY: mirrorY, mirrorZ: mirrorZ,
            rotX: rotX, rotY: rotY, rotZ: rotZ,
            offsetX: 0, offsetY: 0
        )
        let ext = unscaled.extents(halfX, halfY, halfZ)
        let w = max(ext[0] * 2, 0.001)
        let d = max(ext[1] * 2, 0.001)
        let h = max(ext[2] * 2, 0.001)
        let ratio = min((plateW * 0.98) / w, min((plateD * 0.98) / d, (plateH * 0.98) / h))
        let clamped = Self.clampScale(ratio)
        var next = unscaled
        next.scaleX = clamped
        next.scaleY = clamped
        next.scaleZ = clamped
        return next
    }

    /// The 3×3 linear matrix (row-major, nine floats): `Mirror * RotZ * RotY * RotX * Scale`.
    public func matrix3() -> [Float] {
        let rad = Double.pi / 180.0
        let cx = Float(cos(Double(rotX) * rad)), sx = Float(sin(Double(rotX) * rad))
        let cy = Float(cos(Double(rotY) * rad)), sy = Float(sin(Double(rotY) * rad))
        let cz = Float(cos(Double(rotZ) * rad)), sz = Float(sin(Double(rotZ) * rad))
        let msx: Float = mirrorX ? -1 : 1
        let msy: Float = mirrorY ? -1 : 1
        let msz: Float = mirrorZ ? -1 : 1
        var m = [Float](repeating: 0, count: 9)
        m[0] = (cz * cy) * scaleX
        m[1] = (cz * sy * sx - sz * cx) * scaleY
        m[2] = (cz * sy * cx + sz * sx) * scaleZ
        m[3] = (sz * cy) * scaleX
        m[4] = (sz * sy * sx + cz * cx) * scaleY
        m[5] = (sz * sy * cx - cz * sx) * scaleZ
        m[6] = (-sy) * scaleX
        m[7] = (cy * sx) * scaleY
        m[8] = (cy * cx) * scaleZ
        m[0] *= msx; m[1] *= msx; m[2] *= msx
        m[3] *= msy; m[4] *= msy; m[5] *= msy
        m[6] *= msz; m[7] *= msz; m[8] *= msz
        return m
    }

    /// Copy of this transform with the same orientation as `face` resting on the plate.
    ///
    /// Angles are absolute (not accumulated), so this replaces the old "tap Rotate X until it reads
    /// 720°" behaviour. `ModelTransform.kt:66`.
    public func forFace(_ face: Face) -> ModelTransform {
        var next = self
        switch face {
        case .bottom: next.rotX = 0
        case .top: next.rotX = 180
        case .front: next.rotX = 90
        case .back: next.rotX = 270
        case .left: next.rotX = 0
        case .right: next.rotX = 0
        }
        switch face {
        case .left: next.rotY = 270
        case .right: next.rotY = 90
        default: next.rotY = 0
        }
        if face == .top { next.rotZ = 0 }
        return next.normalized()
    }

    /// Which authored bounding-box face currently rests on the build plate (points along world -Z),
    /// or nil when the model is tilted between cardinal faces.
    ///
    /// Checking the rotation matrix directly stays accurate across any sequence of Face taps, 90°
    /// rotations, Z-axis turns, and mirrors - which is why this asks the matrix and not the angles.
    /// `ModelTransform.kt:83`.
    public func downFace() -> Face? {
        let m = ModelTransform(
            mirrorX: false, mirrorY: false, mirrorZ: false,
            rotX: rotX, rotY: rotY, rotZ: rotZ,
            offsetX: offsetX, offsetY: offsetY
        ).matrix3()
        switch m {
        case let m where m[8] > 0.99: return .bottom
        case let m where m[8] < -0.99: return .top
        case let m where m[7] > 0.99: return .front
        case let m where m[7] < -0.99: return .back
        case let m where m[6] > 0.99: return .left
        case let m where m[6] < -0.99: return .right
        default: return nil
        }
    }

    /// Wraps each axis into 0..<360 so repeated 90° turns never accumulate (720° → 0°).
    /// `ModelTransform.kt:97`.
    public func normalized() -> ModelTransform {
        var next = self
        next.rotX = Self.normalizeAngle(rotX)
        next.rotY = Self.normalizeAngle(rotY)
        next.rotZ = Self.normalizeAngle(rotZ)
        return next
    }

    /// Turn this pose `degrees` around one axis. Lives on the pose so the full-screen sheet and the
    /// preview agree on one set of angles. `ModelTransform.kt:109` (Kotlin returns nil for a bad axis
    /// char; the port's `Axis` enum makes that unrepresentable, so the result is non-optional).
    public func rotated(_ axis: Axis, degrees: Float = 90) -> ModelTransform {
        var next = self
        switch axis {
        case .x: next.rotX += degrees
        case .y: next.rotY += degrees
        case .z: next.rotZ += degrees
        }
        return next.normalized()
    }

    /// Flip this pose on one axis. `ModelTransform.kt:121`.
    public func mirrored(_ axis: Axis) -> ModelTransform {
        var next = self
        switch axis {
        case .x: next.mirrorX.toggle()
        case .y: next.mirrorY.toggle()
        case .z: next.mirrorZ.toggle()
        }
        return next.normalized()
    }

    /// Slide this pose on the plate by (dx, dy) mm; the plate check stays with the caller.
    /// `ModelTransform.kt:132`.
    public func nudged(_ dx: Float, _ dy: Float) -> ModelTransform {
        var next = self
        next.offsetX += dx
        next.offsetY += dy
        return next
    }

    /// This pose slid inward until its box stands on the plate, centred on an axis it is too big for.
    /// `ModelTransform.kt clampedOffsetToPlate`.
    public func clampedOffsetToPlate(
        halfX: Float, halfY: Float, halfZ: Float,
        plateW: Float, plateD: Float
    ) -> ModelTransform {
        let ext = extents(halfX, halfY, halfZ)
        let roomX = max(0, plateW / 2 - ext[0])
        let roomY = max(0, plateD / 2 - ext[1])
        var next = self
        next.offsetX = min(max(offsetX, -roomX), roomX)
        next.offsetY = min(max(offsetY, -roomY), roomY)
        return next
    }

    /// Half-extents the plate has to hold for this pose, given the authored half sizes.
    /// `ModelTransform.kt:140`.
    public func extents(_ halfX: Float, _ halfY: Float, _ halfZ: Float) -> [Float] {
        let m = matrix3()
        return [
            abs(m[0]) * halfX + abs(m[1]) * halfY + abs(m[2]) * halfZ,
            abs(m[3]) * halfX + abs(m[4]) * halfY + abs(m[5]) * halfZ,
            abs(m[6]) * halfX + abs(m[7]) * halfY + abs(m[8]) * halfZ,
        ]
    }

    /// `ModelTransform.kt:152` - the single-part plate test the preview runs before accepting a pose.
    public func withinPlate(
        pivotX: Float,
        pivotY: Float,
        halfX: Float,
        halfY: Float,
        halfZ: Float,
        plateMinX: Float,
        plateMaxX: Float,
        plateMinY: Float,
        plateMaxY: Float,
        epsilon: Float
    ) -> Bool {
        let ext = extents(halfX, halfY, halfZ)
        let cx = (plateMinX + plateMaxX) * 0.5 + offsetX
        let cy = (plateMinY + plateMaxY) * 0.5 + offsetY
        return !(
            cx - ext[0] < plateMinX - epsilon || cx + ext[0] > plateMaxX + epsilon
                || cy - ext[1] < plateMinY - epsilon || cy + ext[1] > plateMaxY + epsilon
        )
    }

    /// `[rotX, rotY, rotZ, mirrorX, mirrorY, mirrorZ, offsetX, offsetY, scaleX, scaleY, scaleZ]`
    public func toArray() -> [Float] {
        [
            rotX, rotY, rotZ,
            mirrorX ? 1 : 0,
            mirrorY ? 1 : 0,
            mirrorZ ? 1 : 0,
            offsetX, offsetY,
            scaleX, scaleY, scaleZ,
        ]
    }

    /// 400° → 40°, -90° → 270°. The slicer and the preview both take angles mod 360.
    public static func normalizeAngle(_ deg: Float) -> Float {
        let a = deg.truncatingRemainder(dividingBy: 360)
        return a < 0 ? a + 360 : a
    }

    public static func fromArray(_ t: [Float]) -> ModelTransform {
        guard t.count >= 8 else { return ModelTransform() }
        return ModelTransform(
            mirrorX: t[3] != 0,
            mirrorY: t[4] != 0,
            mirrorZ: t[5] != 0,
            rotX: normalizeAngle(t[0]),
            rotY: normalizeAngle(t[1]),
            rotZ: normalizeAngle(t[2]),
            offsetX: t[6],
            offsetY: t[7],
            scaleX: t.count >= 11 ? t[8] : 1,
            scaleY: t.count >= 11 ? t[9] : 1,
            scaleZ: t.count >= 11 ? t[10] : 1
        )
    }
}
