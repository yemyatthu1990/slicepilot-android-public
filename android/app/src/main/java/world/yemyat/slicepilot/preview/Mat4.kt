package world.yemyat.slicepilot.preview

import kotlin.math.sqrt
import kotlin.math.tan

object Mat4 {
    fun identity(): FloatArray = floatArrayOf(
        1f, 0f, 0f, 0f,
        0f, 1f, 0f, 0f,
        0f, 0f, 1f, 0f,
        0f, 0f, 0f, 1f,
    )

    fun perspective(fovYDegrees: Float, aspect: Float, near: Float, far: Float): FloatArray {
        val f = (1.0 / tan(Math.toRadians(fovYDegrees.toDouble()) / 2.0)).toFloat()
        val out = FloatArray(16)
        out[0] = f / aspect
        out[5] = f
        out[10] = (far + near) / (near - far)
        out[11] = -1f
        out[14] = (2f * far * near) / (near - far)
        return out
    }

    fun lookAt(
        eyeX: Float, eyeY: Float, eyeZ: Float,
        centerX: Float, centerY: Float, centerZ: Float,
        upX: Float, upY: Float, upZ: Float,
    ): FloatArray {
        var fx = centerX - eyeX
        var fy = centerY - eyeY
        var fz = centerZ - eyeZ
        val fl = sqrt(fx * fx + fy * fy + fz * fz).coerceAtLeast(1e-9f)
        fx /= fl; fy /= fl; fz /= fl

        var sx = fy * upZ - fz * upY
        var sy = fz * upX - fx * upZ
        var sz = fx * upY - fy * upX
        val sl = sqrt(sx * sx + sy * sy + sz * sz).coerceAtLeast(1e-9f)
        sx /= sl; sy /= sl; sz /= sl

        val ux = sy * fz - sz * fy
        val uy = sz * fx - sx * fz
        val uz = sx * fy - sy * fx

        val out = FloatArray(16)
        out[0] = sx; out[4] = sy; out[8] = sz
        out[1] = ux; out[5] = uy; out[9] = uz
        out[2] = -fx; out[6] = -fy; out[10] = -fz
        out[12] = -(sx * eyeX + sy * eyeY + sz * eyeZ)
        out[13] = -(ux * eyeX + uy * eyeY + uz * eyeZ)
        out[14] = fx * eyeX + fy * eyeY + fz * eyeZ
        out[3] = 0f; out[7] = 0f; out[11] = 0f; out[15] = 1f
        return out
    }

    fun multiply(a: FloatArray, b: FloatArray): FloatArray {
        val out = FloatArray(16)
        for (c in 0..3) {
            val c0 = c * 4
            val b0 = b[c0]; val b1 = b[c0 + 1]; val b2 = b[c0 + 2]; val b3 = b[c0 + 3]
            for (r in 0..3) {
                out[c0 + r] = a[r] * b0 + a[4 + r] * b1 + a[8 + r] * b2 + a[12 + r] * b3
            }
        }
        return out
    }

    fun modelMatrix(
        m3: FloatArray,
        pivotX: Float, pivotY: Float, pivotZ: Float,
        translateX: Float, translateY: Float, translateZ: Float,
    ): FloatArray {
        val out = FloatArray(16)
        out[0] = m3[0]; out[1] = m3[3]; out[2] = m3[6]
        out[4] = m3[1]; out[5] = m3[4]; out[6] = m3[7]
        out[8] = m3[2]; out[9] = m3[5]; out[10] = m3[8]
        out[12] = translateX - (m3[0] * pivotX + m3[1] * pivotY + m3[2] * pivotZ)
        out[13] = translateY - (m3[3] * pivotX + m3[4] * pivotY + m3[5] * pivotZ)
        out[14] = translateZ - (m3[6] * pivotX + m3[7] * pivotY + m3[8] * pivotZ)
        out[3] = 0f; out[7] = 0f; out[11] = 0f; out[15] = 1f
        return out
    }

    fun translation(tx: Float, ty: Float, tz: Float): FloatArray = floatArrayOf(
        1f, 0f, 0f, 0f,
        0f, 1f, 0f, 0f,
        0f, 0f, 1f, 0f,
        tx, ty, tz, 1f,
    )

    fun transformPoint(m: FloatArray, x: Float, y: Float, z: Float): FloatArray {
        val ox = m[0] * x + m[4] * y + m[8] * z + m[12]
        val oy = m[1] * x + m[5] * y + m[9] * z + m[13]
        val oz = m[2] * x + m[6] * y + m[10] * z + m[14]
        val ow = m[3] * x + m[7] * y + m[11] * z + m[15]
        return if (kotlin.math.abs(ow) > 1e-7f && ow != 1f) {
            floatArrayOf(ox / ow, oy / ow, oz / ow)
        } else {
            floatArrayOf(ox, oy, oz)
        }
    }

    fun transformVector(m: FloatArray, x: Float, y: Float, z: Float): FloatArray = floatArrayOf(
        m[0] * x + m[4] * y + m[8] * z,
        m[1] * x + m[5] * y + m[9] * z,
        m[2] * x + m[6] * y + m[10] * z,
    )

    /** Invert the upper-left 3x3 of a column-major 4x4 matrix, returned as a column-major 4x4 (no translation). */
    fun invertLinear3(m: FloatArray): FloatArray? {
        val a00 = m[0].toDouble(); val a01 = m[4].toDouble(); val a02 = m[8].toDouble()
        val a10 = m[1].toDouble(); val a11 = m[5].toDouble(); val a12 = m[9].toDouble()
        val a20 = m[2].toDouble(); val a21 = m[6].toDouble(); val a22 = m[10].toDouble()

        val c00 = a11 * a22 - a12 * a21
        val c01 = -(a10 * a22 - a12 * a20)
        val c02 = a10 * a21 - a11 * a20
        val det = a00 * c00 + a01 * c01 + a02 * c02
        if (kotlin.math.abs(det) < 1e-12) return null
        val invDet = 1.0 / det

        val c10 = -(a01 * a22 - a02 * a21)
        val c11 = a00 * a22 - a02 * a20
        val c12 = -(a00 * a21 - a01 * a20)
        val c20 = a01 * a12 - a02 * a11
        val c21 = -(a00 * a12 - a02 * a10)
        val c22 = a00 * a11 - a01 * a10

        return floatArrayOf(
            (c00 * invDet).toFloat(), (c01 * invDet).toFloat(), (c02 * invDet).toFloat(), 0f,
            (c10 * invDet).toFloat(), (c11 * invDet).toFloat(), (c12 * invDet).toFloat(), 0f,
            (c20 * invDet).toFloat(), (c21 * invDet).toFloat(), (c22 * invDet).toFloat(), 0f,
            0f, 0f, 0f, 1f,
        )
    }

    /** Full column-major 4x4 matrix inverse via adjugate/cofactors. Returns null if singular. */
    fun invert(m: FloatArray): FloatArray? {
        val inv = DoubleArray(16)
        val a = DoubleArray(16) { m[it].toDouble() }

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

        val det = a[0] * inv[0] + a[1] * inv[4] + a[2] * inv[8] + a[3] * inv[12]
        if (kotlin.math.abs(det) < 1e-12) return null
        val invDet = 1.0 / det
        return FloatArray(16) { (inv[it] * invDet).toFloat() }
    }
}