package world.yemyat.slicepilot.model

/** Layer heights to pick from, as far as the nozzle can print them. */
object LayerHeights {
    private val ALL = listOf(0.08f, 0.10f, 0.12f, 0.16f, 0.20f, 0.24f, 0.28f, 0.32f)

    /** A layer above 80% of the nozzle doesn't hold on to the one below. The slicer lowers it to that (slicepilot_fit_settings). */
    fun fits(
        height: Float,
        nozzle: Float,
    ): Boolean = height <= nozzle * 0.8f + 0.001f

    fun forNozzle(nozzle: Float): List<Float> = ALL.filter { fits(it, nozzle) }.ifEmpty { ALL.take(1) }
}
