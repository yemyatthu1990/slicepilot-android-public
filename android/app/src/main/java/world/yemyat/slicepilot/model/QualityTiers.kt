package world.yemyat.slicepilot.model

import kotlin.math.abs
import kotlin.math.roundToInt

/** Which of a printer's slicer presets the Draft, Standard and Quality levels stand for. */
object QualityTiers {
    private val leadingNumber = Regex("""^\s*(\d*\.\d+)""")

    /**
     * Standard is the "Standard" preset closest to the one the printer's maker starts with
     * ([makerDefault], which not every list offers), Draft the next coarser and Quality the next
     * finer preset. A printer without such a step uses its Standard preset there too.
     */
    fun pick(
        tier: String,
        presets: List<String>,
        makerDefault: String?,
        nozzle: Float,
    ): String? {
        val maker = makerDefault?.substringBefore(';').orEmpty()
        val own = presets.firstOrNull { it == maker } ?: presets.firstOrNull { title(it) == title(maker) }
        val wanted = height(own ?: maker).takeIf { it > 0f && (own != null || it < nozzle * 0.8f - 0.001f) } ?: (nozzle / 2)
        val byDistance =
            compareBy<String>({ (abs(height(it) - wanted) * 1000).roundToInt() }, { it != own }, { -height(it) })
        val standard =
            presets.filter { it.contains("Standard", true) }.minWithOrNull(byDistance)
                ?: own
                ?: presets.minWithOrNull(byDistance)
                ?: return null
        val step =
            when (tier) {
                "Draft" -> presets.filter { height(it) > height(standard) }.named("Draft").minByOrNull(::height)
                "Quality" -> presets.filter { height(it) > 0f && height(it) < height(standard) }.named("Optimal").maxByOrNull(::height)
                else -> null
            }
        return step ?: standard
    }

    private fun List<String>.named(word: String): List<String> = filter { it.contains(word, true) }.ifEmpty { this }

    /** Presets are called after their layer height: "0.20mm Standard @…", "0.24 Draft @…". */
    private fun height(preset: String): Float = leadingNumber.find(preset)?.groupValues?.get(1)?.toFloatOrNull() ?: 0f

    private fun title(preset: String): String = preset.substringBefore('@').trim()
}
