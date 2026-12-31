package world.yemyat.slicepilot.model

import world.yemyat.slicepilot.AppStrings
import world.yemyat.slicepilot.R

/**
 * The engine reports progress with English OrcaSlicer stage text ("Generating infill toolpath 136 / 150",
 * "Generating G-code: seam occlusion raycast", ...). Map it onto a handful of user-facing phases in the
 * app language; unknown text passes through unchanged. The "n / m" counters are left out: they start over with every
 * step of every part, which looks like a loop. The percent shows the progress.
 */
object SliceStageText {
    private val rules: List<Pair<Regex, Int>> =
        listOf(
            Regex("^Loading model") to R.string.slice_stage_loading,
            Regex("^Shifted model to fit prime tower") to R.string.slice_stage_shifted,
            Regex("^Generating G-code") to R.string.slice_stage_gcode,
            Regex("^(Generating support|Support:|Checking support necessity)") to R.string.slice_stage_support,
            Regex("^Detect overhangs") to R.string.slice_stage_overhangs,
            Regex("^Generating skirt") to R.string.slice_stage_skirt,
            Regex("^Generating infill") to R.string.slice_stage_infill,
            Regex("^Generating walls") to R.string.slice_stage_walls,
            Regex("^(Optimizing toolpath|Finalizing layers)") to R.string.slice_stage_optimizing,
            Regex("^(Slicing|Assigning regions|Segmenting|Merging colour regions|Applying colour regions|Z contour)") to R.string.slice_stage_slicing,
        )

    fun localize(raw: String): String {
        val text = raw.trim()
        val id = rules.firstOrNull { it.first.containsMatchIn(text) }?.second ?: return raw
        return AppStrings.get(id)
    }
}
