package world.yemyat.slicepilot.preview

import world.yemyat.slicepilot.model.MeshData
import world.yemyat.slicepilot.model.TextStamp
import kotlin.math.abs
import kotlin.math.sqrt

/** Result of picking a point on a model surface, expressed in centered object coordinates. */
data class SurfaceHit(
    val partIndex: Int,
    val originX: Float,
    val originY: Float,
    val originZ: Float,
    val rightX: Float,
    val rightY: Float,
    val rightZ: Float,
    val upX: Float,
    val upY: Float,
    val upZ: Float,
    val normalX: Float,
    val normalY: Float,
    val normalZ: Float,
)

/**
 * Pure-Kotlin ray-triangle picker against [MeshData] for tap-to-place text engraving/embossing.
 * Operates in object-local space per part (one matrix invert per part instead of transforming
 * every triangle), then builds the right-reading tangent basis in world space and maps it back
 * through `inv(linear)` so text stays undistorted on scaled or mirrored models.
 */
object MeshRaycaster {
    data class PickTarget(
        val partIndex: Int,
        val indexOffset: Int,
        val indexCount: Int,
        val pivotX: Float,
        val pivotY: Float,
        val pivotZ: Float,
        val worldMatrix: FloatArray,
    )

    fun raycastScreenTap(
        mesh: MeshData,
        targets: List<PickTarget>,
        screenX: Float,
        screenY: Float,
        viewportWidth: Float,
        viewportHeight: Float,
        viewProjection: FloatArray,
    ): SurfaceHit? {
        if (viewportWidth <= 1f || viewportHeight <= 1f || targets.isEmpty()) return null
        val invVp = Mat4.invert(viewProjection) ?: return null
        val ndcX = (2f * screenX / viewportWidth) - 1f
        val ndcY = 1f - (2f * screenY / viewportHeight)
        val nearPt = Mat4.transformPoint(invVp, ndcX, ndcY, -1f)
        val farPt = Mat4.transformPoint(invVp, ndcX, ndcY, 1f)
        val dx = farPt[0] - nearPt[0]
        val dy = farPt[1] - nearPt[1]
        val dz = farPt[2] - nearPt[2]
        val len = sqrt(dx * dx + dy * dy + dz * dz)
        if (len < 1e-6f) return null
        return raycastWorldRay(
            mesh = mesh,
            targets = targets,
            rayOrigin = nearPt,
            rayDir = floatArrayOf(dx / len, dy / len, dz / len),
        )
    }

    /**
     * Casts a ray straight down from above the center of [target] (falling back to the top center
     * of its world bounding box if the center is hollow, like a ring or vase).
     */
    fun defaultTopPlacement(
        mesh: MeshData,
        target: PickTarget,
        halfX: Float,
        halfY: Float,
        halfZ: Float,
    ): SurfaceHit {
        val centerWorld = Mat4.transformPoint(target.worldMatrix, target.pivotX, target.pivotY, target.pivotZ)
        val rayOrigin = floatArrayOf(centerWorld[0], centerWorld[1], centerWorld[2] + maxOf(halfX, halfY, halfZ) * 4f + 50f)
        val rayDir = floatArrayOf(0f, 0f, -1f)
        val hit = raycastWorldRay(mesh, listOf(target), rayOrigin, rayDir)
        if (hit != null) return hit

        // Fallback: place at the top center of the posed bounding box facing +Z.
        val m = target.worldMatrix
        val extZ = abs(m[2]) * halfX + abs(m[6]) * halfY + abs(m[10]) * halfZ
        val topWorld = floatArrayOf(centerWorld[0], centerWorld[1], centerWorld[2] + extZ)
        return buildSurfaceHit(
            target = target,
            worldPoint = topWorld,
            worldNormal = floatArrayOf(0f, 0f, 1f),
        )
    }

    fun raycastWorldRay(
        mesh: MeshData,
        targets: List<PickTarget>,
        rayOrigin: FloatArray,
        rayDir: FloatArray,
    ): SurfaceHit? {
        val pos = mesh.positions
        val idx = mesh.indices
        var bestDist = Float.POSITIVE_INFINITY
        var bestTarget: PickTarget? = null
        var bestWorldHit: FloatArray? = null
        var bestWorldNormal: FloatArray? = null

        for (target in targets) {
            val invWorld = Mat4.invert(target.worldMatrix) ?: continue
            val invLin = Mat4.invertLinear3(target.worldMatrix) ?: continue
            val oLocal = Mat4.transformPoint(invWorld, rayOrigin[0], rayOrigin[1], rayOrigin[2])
            val dLocal = Mat4.transformVector(invWorld, rayDir[0], rayDir[1], rayDir[2])

            val start = target.indexOffset.coerceAtLeast(0)
            val end = (target.indexOffset + target.indexCount).coerceAtMost(idx.size)
            var bestLocalT = Float.POSITIVE_INFINITY
            var hitNx = 0f
            var hitNy = 0f
            var hitNz = 1f

            var i = start
            while (i + 2 < end) {
                val i0 = idx[i] * 3
                val i1 = idx[i + 1] * 3
                val i2 = idx[i + 2] * 3
                if (i0 >= 0 && i1 >= 0 && i2 >= 0 && i0 + 2 < pos.size && i1 + 2 < pos.size && i2 + 2 < pos.size) {
                    val v0x = pos[i0]; val v0y = pos[i0 + 1]; val v0z = pos[i0 + 2]
                    val e1x = pos[i1] - v0x; val e1y = pos[i1 + 1] - v0y; val e1z = pos[i1 + 2] - v0z
                    val e2x = pos[i2] - v0x; val e2y = pos[i2 + 1] - v0y; val e2z = pos[i2 + 2] - v0z

                    val px = dLocal[1] * e2z - dLocal[2] * e2y
                    val py = dLocal[2] * e2x - dLocal[0] * e2z
                    val pz = dLocal[0] * e2y - dLocal[1] * e2x
                    val det = e1x * px + e1y * py + e1z * pz
                    if (abs(det) > 1e-8f) {
                        val invDet = 1f / det
                        val tx = oLocal[0] - v0x; val ty = oLocal[1] - v0y; val tz = oLocal[2] - v0z
                        val u = (tx * px + ty * py + tz * pz) * invDet
                        if (u >= 0f && u <= 1f) {
                            val qx = ty * e1z - tz * e1y
                            val qy = tz * e1x - tx * e1z
                            val qz = tx * e1y - ty * e1x
                            val v = (dLocal[0] * qx + dLocal[1] * qy + dLocal[2] * qz) * invDet
                            if (v >= 0f && u + v <= 1f) {
                                val t = (e2x * qx + e2y * qy + e2z * qz) * invDet
                                if (t > 1e-4f && t < bestLocalT) {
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

            if (bestLocalT.isFinite()) {
                val localHitX = oLocal[0] + bestLocalT * dLocal[0]
                val localHitY = oLocal[1] + bestLocalT * dLocal[1]
                val localHitZ = oLocal[2] + bestLocalT * dLocal[2]
                val wHit = Mat4.transformPoint(target.worldMatrix, localHitX, localHitY, localHitZ)
                val wx = wHit[0] - rayOrigin[0]
                val wy = wHit[1] - rayOrigin[1]
                val wz = wHit[2] - rayOrigin[2]
                val wDist = wx * rayDir[0] + wy * rayDir[1] + wz * rayDir[2]
                if (wDist > 0f && wDist < bestDist) {
                    // Transform normal by inverse-transpose of linear 3x3: n_world = (invLin)^T * n_local.
                    var wnx = invLin[0] * hitNx + invLin[1] * hitNy + invLin[2] * hitNz
                    var wny = invLin[4] * hitNx + invLin[5] * hitNy + invLin[6] * hitNz
                    var wnz = invLin[8] * hitNx + invLin[9] * hitNy + invLin[10] * hitNz
                    val nLen = sqrt(wnx * wnx + wny * wny + wnz * wnz).coerceAtLeast(1e-6f)
                    wnx /= nLen; wny /= nLen; wnz /= nLen
                    // Ensure normal faces the camera ray so text always faces outward toward the tap.
                    if (wnx * rayDir[0] + wny * rayDir[1] + wnz * rayDir[2] > 0f) {
                        wnx = -wnx; wny = -wny; wnz = -wnz
                    }
                    bestDist = wDist
                    bestTarget = target
                    bestWorldHit = wHit
                    bestWorldNormal = floatArrayOf(wnx, wny, wnz)
                }
            }
        }

        val target = bestTarget ?: return null
        val worldHit = bestWorldHit ?: return null
        val worldNormal = bestWorldNormal ?: return null
        return buildSurfaceHit(target, worldHit, worldNormal)
    }

    private fun buildSurfaceHit(
        target: PickTarget,
        worldPoint: FloatArray,
        worldNormal: FloatArray,
    ): SurfaceHit {
        val invWorld = Mat4.invert(target.worldMatrix) ?: Mat4.identity()
        val invLin = Mat4.invertLinear3(target.worldMatrix) ?: Mat4.identity()

        val rawHit = Mat4.transformPoint(invWorld, worldPoint[0], worldPoint[1], worldPoint[2])
        val originX = rawHit[0] - target.pivotX
        val originY = rawHit[1] - target.pivotY
        val originZ = rawHit[2] - target.pivotZ

        val (worldRight, worldUp, unitNormal) =
            TextStamp.worldBasisFromNormal(worldNormal[0], worldNormal[1], worldNormal[2])
        val localRight = Mat4.transformVector(invLin, worldRight[0], worldRight[1], worldRight[2])
        val localUp = Mat4.transformVector(invLin, worldUp[0], worldUp[1], worldUp[2])
        val localNormal = Mat4.transformVector(invLin, unitNormal[0], unitNormal[1], unitNormal[2])

        return SurfaceHit(
            partIndex = target.partIndex,
            originX = originX,
            originY = originY,
            originZ = originZ,
            rightX = localRight[0],
            rightY = localRight[1],
            rightZ = localRight[2],
            upX = localUp[0],
            upY = localUp[1],
            upZ = localUp[2],
            normalX = localNormal[0],
            normalY = localNormal[1],
            normalZ = localNormal[2],
        )
    }
}
