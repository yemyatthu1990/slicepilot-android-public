package world.yemyat.slicepilot.model

import kotlin.math.cos
import kotlin.math.sin
import kotlin.math.sqrt

enum class TextStampMode(
    val label: String,
) {
    ENGRAVE("Engrave"),
    EMBOSS("Emboss"),
}

data class TextFont(
    val id: String,
    val label: String,
    val assetFile: String,
) {
    companion object {
        const val DEFAULT_ID = "sans_bold"

        val BUNDLED: List<TextFont> =
            listOf(
                TextFont(id = "sans_bold", label = "Sans Bold", assetFile = "DejaVuSans-Bold.ttf"),
                TextFont(id = "sans", label = "Sans", assetFile = "DejaVuSans.ttf"),
                TextFont(id = "serif_bold", label = "Serif", assetFile = "DejaVuSerif-Bold.ttf"),
                TextFont(id = "mono_bold", label = "Mono", assetFile = "DejaVuSansMono-Bold.ttf"),
            )

        fun byId(id: String): TextFont = BUNDLED.firstOrNull { it.id == id } ?: BUNDLED.first()
    }
}

/**
 * One text engraving or embossing stamp anchored to a model (or a specific part of a multi-part
 * 3MF) in centered object coordinates (relative to the target mesh's raw bounding-box center).
 *
 * Storing the placement basis `(right, up, normal)` in centered object space means:
 * 1. If the model was already scaled or mirrored when the user tapped a face, the basis cancels
 *    the existing linear transform so the text stays undistorted and right-reading in mm.
 * 2. If the user subsequently rotates, mirrors, moves, or resizes the model, the stamp rides
 *    with the model in both the 3D preview and the sliced G-code.
 */
data class TextStamp(
    val id: Long,
    val partIndex: Int = -1,
    val text: String = "SlicePilot",
    val fontId: String = TextFont.DEFAULT_ID,
    val sizeMm: Float = 10f,
    val depthMm: Float = 1.0f,
    val mode: TextStampMode = TextStampMode.ENGRAVE,
    val extruder: Int = 0,
    val originX: Float = 0f,
    val originY: Float = 0f,
    val originZ: Float = 0f,
    val rightX: Float = 1f,
    val rightY: Float = 0f,
    val rightZ: Float = 0f,
    val upX: Float = 0f,
    val upY: Float = 1f,
    val upZ: Float = 0f,
    val normalX: Float = 0f,
    val normalY: Float = 0f,
    val normalZ: Float = 1f,
    val rotationDeg: Float = 0f,
    val shiftU: Float = 0f,
    val shiftV: Float = 0f,
) {
    val isEngrave: Boolean get() = mode == TextStampMode.ENGRAVE

    /**
     * Column-major 4x4 transform mapping text-local mm coordinates into centered object space
     * (before the object's pose linear transform is applied).
     */
    fun localCenteredMatrix(): FloatArray {
        val rad = Math.toRadians(rotationDeg.toDouble())
        val c = cos(rad).toFloat()
        val s = sin(rad).toFloat()

        val ux = c * rightX + s * upX
        val uy = c * rightY + s * upY
        val uz = c * rightZ + s * upZ

        val vx = -s * rightX + c * upX
        val vy = -s * rightY + c * upY
        val vz = -s * rightZ + c * upZ

        val px = originX + shiftU * rightX + shiftV * upX
        val py = originY + shiftU * rightY + shiftV * upY
        val pz = originZ + shiftU * rightZ + shiftV * upZ

        return floatArrayOf(
            ux, uy, uz, 0f,
            vx, vy, vz, 0f,
            normalX, normalY, normalZ, 0f,
            px, py, pz, 1f,
        )
    }

    companion object {
        const val MIN_SIZE_MM = 3f
        const val MAX_SIZE_MM = 60f
        const val MIN_DEPTH_MM = 0.4f
        const val MAX_DEPTH_MM = 5.0f

        /**
         * Build a right-handed orthonormal basis `(right, up, normal)` in world space for a
         * surface with unit outward normal `(nx, ny, nz)` (matching Slic3r::Emboss::suggest_up).
         */
        fun worldBasisFromNormal(
            nx: Float,
            ny: Float,
            nz: Float,
        ): Triple<FloatArray, FloatArray, FloatArray> {
            val nLen = sqrt(nx * nx + ny * ny + nz * nz).coerceAtLeast(1e-6f)
            val ux = nx / nLen
            val uy = ny / nLen
            val uz = nz / nLen

            // Top/bottom faces use +Y as "up" so text reads left-to-right from the front of the bed;
            // side walls use +Z as "up" so text stands upright.
            val refX = 0f
            val refY = if (kotlin.math.abs(uz) > 0.9f) 1f else 0f
            val refZ = if (kotlin.math.abs(uz) > 0.9f) 0f else 1f

            // right = ref x normal? No: we want right x up = normal, so right = up x normal.
            // First project ref onto tangent plane: up = normalize(ref - (ref·n)n).
            val dot = refX * ux + refY * uy + refZ * uz
            var upX = refX - dot * ux
            var upY = refY - dot * uy
            var upZ = refZ - dot * uz
            val upLen = sqrt(upX * upX + upY * upY + upZ * upZ).coerceAtLeast(1e-6f)
            upX /= upLen
            upY /= upLen
            upZ /= upLen

            // right = up x normal (so right x up = normal -> right-handed!)
            var rx = upY * uz - upZ * uy
            var ry = upZ * ux - upX * uz
            var rz = upX * uy - upY * ux
            val rLen = sqrt(rx * rx + ry * ry + rz * rz).coerceAtLeast(1e-6f)
            rx /= rLen
            ry /= rLen
            rz /= rLen

            // Recompute up = normal x right for strict orthogonality.
            val fx = uy * rz - uz * ry
            val fy = uz * rx - ux * rz
            val fz = ux * ry - uy * rx

            return Triple(
                floatArrayOf(rx, ry, rz),
                floatArrayOf(fx, fy, fz),
                floatArrayOf(ux, uy, uz),
            )
        }
    }
}

/** Packed parallel arrays ready for Intent extras and [world.yemyat.slicepilot.NativeLib.nativeSetTextModifiers]. */
data class PackedTextModifiers(
    val partIndices: IntArray,
    val texts: Array<String>,
    val fontPaths: Array<String>,
    val sizes: FloatArray,
    val depths: FloatArray,
    val engraves: BooleanArray,
    val extruders: IntArray,
    val matrices: FloatArray,
) {
    val count: Int get() = partIndices.size

    companion object {
        fun from(
            stamps: List<TextStamp>,
            fontPathResolver: (String) -> String,
        ): PackedTextModifiers? {
            val valid = stamps.filter { it.text.isNotBlank() }
            if (valid.isEmpty()) return null
            val n = valid.size
            val partIndices = IntArray(n)
            val texts = Array(n) { "" }
            val fontPaths = Array(n) { "" }
            val sizes = FloatArray(n)
            val depths = FloatArray(n)
            val engraves = BooleanArray(n)
            val extruders = IntArray(n)
            val matrices = FloatArray(n * 16)
            for (i in valid.indices) {
                val s = valid[i]
                partIndices[i] = s.partIndex
                texts[i] = s.text
                fontPaths[i] = fontPathResolver(s.fontId)
                sizes[i] = s.sizeMm
                depths[i] = s.depthMm
                engraves[i] = s.isEngrave
                extruders[i] = s.extruder
                val m = s.localCenteredMatrix()
                System.arraycopy(m, 0, matrices, i * 16, 16)
            }
            return PackedTextModifiers(partIndices, texts, fontPaths, sizes, depths, engraves, extruders, matrices)
        }
    }
}
