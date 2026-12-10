//
//  MeshRaycaster.swift
//
//  Port of Android `preview/MeshRaycaster.kt` (tap-to-place for text stamps) plus the `Mat4.kt`
//  helpers it needs. Matrices are column-major `[Float]` of 16, exactly as on Android, so the maths
//  stays a line-for-line port and runs (and is tested) without Apple's `simd`.
//

import Foundation

/// Result of picking a point on a model surface, expressed in centered object coordinates.
public struct SurfaceHit: Hashable, Sendable {
    public let partIndex: Int
    public let originX: Float
    public let originY: Float
    public let originZ: Float
    public let rightX: Float
    public let rightY: Float
    public let rightZ: Float
    public let upX: Float
    public let upY: Float
    public let upZ: Float
    public let normalX: Float
    public let normalY: Float
    public let normalZ: Float
}

/// Column-major 4x4 helpers (`preview/Mat4.kt`).
public enum Mat4 {
    public static func identity() -> [Float] {
        [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1]
    }

    public static func translation(_ tx: Float, _ ty: Float, _ tz: Float) -> [Float] {
        [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, tx, ty, tz, 1]
    }

    public static func multiply(_ a: [Float], _ b: [Float]) -> [Float] {
        var out = [Float](repeating: 0, count: 16)
        for c in 0..<4 {
            let c0 = c * 4
            let b0 = b[c0], b1 = b[c0 + 1], b2 = b[c0 + 2], b3 = b[c0 + 3]
            for r in 0..<4 {
                out[c0 + r] = a[r] * b0 + a[4 + r] * b1 + a[8 + r] * b2 + a[12 + r] * b3
            }
        }
        return out
    }

    public static func transformPoint(_ m: [Float], _ x: Float, _ y: Float, _ z: Float) -> [Float] {
        let ox = m[0] * x + m[4] * y + m[8] * z + m[12]
        let oy = m[1] * x + m[5] * y + m[9] * z + m[13]
        let oz = m[2] * x + m[6] * y + m[10] * z + m[14]
        let ow = m[3] * x + m[7] * y + m[11] * z + m[15]
        if abs(ow) > 1e-7 && ow != 1 {
            return [ox / ow, oy / ow, oz / ow]
        }
        return [ox, oy, oz]
    }

    public static func transformVector(_ m: [Float], _ x: Float, _ y: Float, _ z: Float) -> [Float] {
        [
            m[0] * x + m[4] * y + m[8] * z,
            m[1] * x + m[5] * y + m[9] * z,
            m[2] * x + m[6] * y + m[10] * z,
        ]
    }

    /// Inverse of the upper-left 3x3, returned as a column-major 4x4 with no translation.
    public static func invertLinear3(_ m: [Float]) -> [Float]? {
        let a00 = Double(m[0]), a01 = Double(m[4]), a02 = Double(m[8])
        let a10 = Double(m[1]), a11 = Double(m[5]), a12 = Double(m[9])
        let a20 = Double(m[2]), a21 = Double(m[6]), a22 = Double(m[10])

        let c00 = a11 * a22 - a12 * a21
        let c01 = -(a10 * a22 - a12 * a20)
        let c02 = a10 * a21 - a11 * a20
        let det = a00 * c00 + a01 * c01 + a02 * c02
        if abs(det) < 1e-12 { return nil }
        let invDet = 1.0 / det

        let c10 = -(a01 * a22 - a02 * a21)
        let c11 = a00 * a22 - a02 * a20
        let c12 = -(a00 * a21 - a01 * a20)
        let c20 = a01 * a12 - a02 * a11
        let c21 = -(a00 * a12 - a02 * a10)
        let c22 = a00 * a11 - a01 * a10

        return [
            Float(c00 * invDet), Float(c01 * invDet), Float(c02 * invDet), 0,
            Float(c10 * invDet), Float(c11 * invDet), Float(c12 * invDet), 0,
            Float(c20 * invDet), Float(c21 * invDet), Float(c22 * invDet), 0,
            0, 0, 0, 1,
        ]
    }

    /// Full 4x4 inverse via cofactors; nil if singular.
    public static func invert(_ m: [Float]) -> [Float]? {
        let a = m.map(Double.init)
        var inv = [Double](repeating: 0, count: 16)
        inv[0] = a[5] * a[10] * a[15] - a[5] * a[11] * a[14] - a[9] * a[6] * a[15] + a[9] * a[7] * a[14] + a[13] * a[6] * a[11] - a[13] * a[7] * a[10]
        inv[4] = -a[4] * a[10] * a[15] + a[4] * a[11] * a[14] + a[8] * a[6] * a[15] - a[8] * a[7] * a[14] - a[12] * a[6] * a[11] + a[12] * a[7] * a[10]
        inv[8] = a[4] * a[9] * a[15] - a[4] * a[11] * a[13] - a[8] * a[5] * a[15] + a[8] * a[7] * a[13] + a[12] * a[5] * a[11] - a[12] * a[7] * a[9]
        inv[12] = -a[4] * a[9] * a[14] + a[4] * a[10] * a[13] + a[8] * a[5] * a[14] - a[8] * a[6] * a[13] - a[12] * a[5] * a[10] + a[12] * a[6] * a[9]
        inv[1] = -a[1] * a[10] * a[15] + a[1] * a[11] * a[14] + a[9] * a[2] * a[15] - a[9] * a[3] * a[14] - a[13] * a[2] * a[11] + a[13] * a[3] * a[10]
        inv[5] = a[0] * a[10] * a[15] - a[0] * a[11] * a[14] - a[8] * a[2] * a[15] + a[8] * a[3] * a[14] + a[12] * a[2] * a[11] - a[12] * a[3] * a[10]
        inv[9] = -a[0] * a[9] * a[15] + a[0] * a[11] * a[13] + a[8] * a[1] * a[15] - a[8] * a[3] * a[13] - a[12] * a[1] * a[11] + a[12] * a[3] * a[9]
        inv[13] = a[0] * a[9] * a[14] - a[0] * a[10] * a[13] - a[8] * a[1] * a[14] + a[8] * a[2] * a[13] + a[12] * a[1] * a[10] - a[12] * a[2] * a[9]
        inv[2] = a[1] * a[6] * a[15] - a[1] * a[7] * a[14] - a[5] * a[2] * a[15] + a[5] * a[3] * a[14] + a[13] * a[2] * a[7] - a[13] * a[3] * a[6]
        inv[6] = -a[0] * a[6] * a[15] + a[0] * a[7] * a[14] + a[4] * a[2] * a[15] - a[4] * a[3] * a[14] - a[12] * a[2] * a[7] + a[12] * a[3] * a[6]
        inv[10] = a[0] * a[5] * a[15] - a[0] * a[7] * a[13] - a[4] * a[1] * a[15] + a[4] * a[3] * a[13] + a[12] * a[1] * a[7] - a[12] * a[3] * a[5]
        inv[14] = -a[0] * a[5] * a[14] + a[0] * a[6] * a[13] + a[4] * a[1] * a[14] - a[4] * a[2] * a[13] - a[12] * a[1] * a[6] + a[12] * a[2] * a[5]
        inv[3] = -a[1] * a[6] * a[11] + a[1] * a[7] * a[10] + a[5] * a[2] * a[11] - a[5] * a[3] * a[10] - a[9] * a[2] * a[7] + a[9] * a[3] * a[6]
        inv[7] = a[0] * a[6] * a[11] - a[0] * a[7] * a[10] - a[4] * a[2] * a[11] + a[4] * a[3] * a[10] + a[8] * a[2] * a[7] - a[8] * a[3] * a[6]
        inv[11] = -a[0] * a[5] * a[11] + a[0] * a[7] * a[9] + a[4] * a[1] * a[11] - a[4] * a[3] * a[9] - a[8] * a[1] * a[7] + a[8] * a[3] * a[5]
        inv[15] = a[0] * a[5] * a[10] - a[0] * a[6] * a[9] - a[4] * a[1] * a[10] + a[4] * a[2] * a[9] + a[8] * a[1] * a[6] - a[8] * a[2] * a[5]

        let det = a[0] * inv[0] + a[1] * inv[4] + a[2] * inv[8] + a[3] * inv[12]
        if abs(det) < 1e-12 { return nil }
        let invDet = 1.0 / det
        return inv.map { Float($0 * invDet) }
    }
}

/// Ray-triangle picker against ``MeshData`` for tap-to-place text. Works in object-local space per
/// part (one matrix inverse per part instead of transforming every triangle), then builds the
/// right-reading tangent basis in world space and maps it back through `inv(linear)` so text stays
/// undistorted on scaled or mirrored models.
public enum MeshRaycaster {
    public struct PickTarget: Sendable {
        public let partIndex: Int
        public let indexOffset: Int
        public let indexCount: Int
        public let pivotX: Float
        public let pivotY: Float
        public let pivotZ: Float
        /// Column-major object -> world matrix the renderer draws this part with.
        public let worldMatrix: [Float]

        public init(
            partIndex: Int,
            indexOffset: Int,
            indexCount: Int,
            pivotX: Float,
            pivotY: Float,
            pivotZ: Float,
            worldMatrix: [Float]
        ) {
            self.partIndex = partIndex
            self.indexOffset = indexOffset
            self.indexCount = indexCount
            self.pivotX = pivotX
            self.pivotY = pivotY
            self.pivotZ = pivotZ
            self.worldMatrix = worldMatrix
        }
    }

    /// Unproject a tap through the inverse view-projection. `ndcNearZ` is the clip-space depth of
    /// the near plane: -1 for GL (Android), 0 for Metal.
    public static func raycastScreenTap(
        mesh: MeshData,
        targets: [PickTarget],
        screenX: Float,
        screenY: Float,
        viewportWidth: Float,
        viewportHeight: Float,
        viewProjection: [Float],
        ndcNearZ: Float = -1
    ) -> SurfaceHit? {
        guard viewportWidth > 1, viewportHeight > 1, !targets.isEmpty,
              let invVp = Mat4.invert(viewProjection)
        else { return nil }
        let ndcX = (2 * screenX / viewportWidth) - 1
        let ndcY = 1 - (2 * screenY / viewportHeight)
        let nearPt = Mat4.transformPoint(invVp, ndcX, ndcY, ndcNearZ)
        let farPt = Mat4.transformPoint(invVp, ndcX, ndcY, 1)
        let dx = farPt[0] - nearPt[0]
        let dy = farPt[1] - nearPt[1]
        let dz = farPt[2] - nearPt[2]
        let len = (dx * dx + dy * dy + dz * dz).squareRoot()
        guard len >= 1e-6 else { return nil }
        return raycastWorldRay(mesh: mesh, targets: targets, rayOrigin: nearPt, rayDir: [dx / len, dy / len, dz / len])
    }

    /// Cast straight down from above the center of `target` (falling back to the top center of its
    /// posed bounding box when the center is hollow, like a ring or a vase).
    public static func defaultTopPlacement(
        mesh: MeshData,
        target: PickTarget,
        halfX: Float,
        halfY: Float,
        halfZ: Float
    ) -> SurfaceHit {
        let centerWorld = Mat4.transformPoint(target.worldMatrix, target.pivotX, target.pivotY, target.pivotZ)
        let rayOrigin = [centerWorld[0], centerWorld[1], centerWorld[2] + max(halfX, halfY, halfZ) * 4 + 50]
        if let hit = raycastWorldRay(mesh: mesh, targets: [target], rayOrigin: rayOrigin, rayDir: [0, 0, -1]) {
            return hit
        }
        let m = target.worldMatrix
        let extZ = abs(m[2]) * halfX + abs(m[6]) * halfY + abs(m[10]) * halfZ
        let topWorld = [centerWorld[0], centerWorld[1], centerWorld[2] + extZ]
        return buildSurfaceHit(target: target, worldPoint: topWorld, worldNormal: [0, 0, 1])
    }

    public static func raycastWorldRay(
        mesh: MeshData,
        targets: [PickTarget],
        rayOrigin: [Float],
        rayDir: [Float]
    ) -> SurfaceHit? {
        let pos = mesh.positions
        let idx = mesh.indices
        var bestDist = Float.infinity
        var bestTarget: PickTarget?
        var bestWorldHit: [Float]?
        var bestWorldNormal: [Float]?

        for target in targets {
            guard let invWorld = Mat4.invert(target.worldMatrix),
                  let invLin = Mat4.invertLinear3(target.worldMatrix)
            else { continue }
            let oLocal = Mat4.transformPoint(invWorld, rayOrigin[0], rayOrigin[1], rayOrigin[2])
            let dLocal = Mat4.transformVector(invWorld, rayDir[0], rayDir[1], rayDir[2])

            let start = max(target.indexOffset, 0)
            let end = min(target.indexOffset + target.indexCount, idx.count)
            var bestLocalT = Float.infinity
            var hitNx: Float = 0
            var hitNy: Float = 0
            var hitNz: Float = 1

            var i = start
            while i + 2 < end {
                let i0 = idx[i] * 3
                let i1 = idx[i + 1] * 3
                let i2 = idx[i + 2] * 3
                if i0 >= 0, i1 >= 0, i2 >= 0, i0 + 2 < pos.count, i1 + 2 < pos.count, i2 + 2 < pos.count {
                    let v0x = pos[i0], v0y = pos[i0 + 1], v0z = pos[i0 + 2]
                    let e1x = pos[i1] - v0x, e1y = pos[i1 + 1] - v0y, e1z = pos[i1 + 2] - v0z
                    let e2x = pos[i2] - v0x, e2y = pos[i2 + 1] - v0y, e2z = pos[i2 + 2] - v0z

                    let px = dLocal[1] * e2z - dLocal[2] * e2y
                    let py = dLocal[2] * e2x - dLocal[0] * e2z
                    let pz = dLocal[0] * e2y - dLocal[1] * e2x
                    let det = e1x * px + e1y * py + e1z * pz
                    if abs(det) > 1e-8 {
                        let invDet = 1 / det
                        let tx = oLocal[0] - v0x, ty = oLocal[1] - v0y, tz = oLocal[2] - v0z
                        let u = (tx * px + ty * py + tz * pz) * invDet
                        if u >= 0 && u <= 1 {
                            let qx = ty * e1z - tz * e1y
                            let qy = tz * e1x - tx * e1z
                            let qz = tx * e1y - ty * e1x
                            let v = (dLocal[0] * qx + dLocal[1] * qy + dLocal[2] * qz) * invDet
                            if v >= 0 && u + v <= 1 {
                                let t = (e2x * qx + e2y * qy + e2z * qz) * invDet
                                if t > 1e-4 && t < bestLocalT {
                                    bestLocalT = t
                                    hitNx = e1y * e2z - e1z * e2y
                                    hitNy = e1z * e2x - e1x * e2z
                                    hitNz = e1x * e2y - e1y * e2x
                                }
                            }
                        }
                    }
                }
                i += 3
            }

            if bestLocalT.isFinite {
                let lx = oLocal[0] + bestLocalT * dLocal[0]
                let ly = oLocal[1] + bestLocalT * dLocal[1]
                let lz = oLocal[2] + bestLocalT * dLocal[2]
                let wHit = Mat4.transformPoint(target.worldMatrix, lx, ly, lz)
                let wx = wHit[0] - rayOrigin[0]
                let wy = wHit[1] - rayOrigin[1]
                let wz = wHit[2] - rayOrigin[2]
                let wDist = wx * rayDir[0] + wy * rayDir[1] + wz * rayDir[2]
                if wDist > 0 && wDist < bestDist {
                    // n_world = (invLin)^T * n_local.
                    var wnx = invLin[0] * hitNx + invLin[1] * hitNy + invLin[2] * hitNz
                    var wny = invLin[4] * hitNx + invLin[5] * hitNy + invLin[6] * hitNz
                    var wnz = invLin[8] * hitNx + invLin[9] * hitNy + invLin[10] * hitNz
                    let nLen = max((wnx * wnx + wny * wny + wnz * wnz).squareRoot(), 1e-6)
                    wnx /= nLen; wny /= nLen; wnz /= nLen
                    // Face the normal against the ray so text always faces out toward the tap.
                    if wnx * rayDir[0] + wny * rayDir[1] + wnz * rayDir[2] > 0 {
                        wnx = -wnx; wny = -wny; wnz = -wnz
                    }
                    bestDist = wDist
                    bestTarget = target
                    bestWorldHit = wHit
                    bestWorldNormal = [wnx, wny, wnz]
                }
            }
        }

        guard let target = bestTarget, let worldHit = bestWorldHit, let worldNormal = bestWorldNormal else {
            return nil
        }
        return buildSurfaceHit(target: target, worldPoint: worldHit, worldNormal: worldNormal)
    }

    private static func buildSurfaceHit(target: PickTarget, worldPoint: [Float], worldNormal: [Float]) -> SurfaceHit {
        let invWorld = Mat4.invert(target.worldMatrix) ?? Mat4.identity()
        let invLin = Mat4.invertLinear3(target.worldMatrix) ?? Mat4.identity()

        let rawHit = Mat4.transformPoint(invWorld, worldPoint[0], worldPoint[1], worldPoint[2])
        let basis = TextStamp.worldBasisFromNormal(worldNormal[0], worldNormal[1], worldNormal[2])
        let localRight = Mat4.transformVector(invLin, basis.right[0], basis.right[1], basis.right[2])
        let localUp = Mat4.transformVector(invLin, basis.up[0], basis.up[1], basis.up[2])
        let localNormal = Mat4.transformVector(invLin, basis.normal[0], basis.normal[1], basis.normal[2])

        return SurfaceHit(
            partIndex: target.partIndex,
            originX: rawHit[0] - target.pivotX,
            originY: rawHit[1] - target.pivotY,
            originZ: rawHit[2] - target.pivotZ,
            rightX: localRight[0],
            rightY: localRight[1],
            rightZ: localRight[2],
            upX: localUp[0],
            upY: localUp[1],
            upZ: localUp[2],
            normalX: localNormal[0],
            normalY: localNormal[1],
            normalZ: localNormal[2]
        )
    }
}
