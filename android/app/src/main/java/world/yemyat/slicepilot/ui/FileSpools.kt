package world.yemyat.slicepilot.ui

import world.yemyat.slicepilot.cloud.LoadedTray
import world.yemyat.slicepilot.cloud.PrintSlot
import world.yemyat.slicepilot.model.GcodePreviewParser
import world.yemyat.slicepilot.model.GcodeStats
import world.yemyat.slicepilot.repo.FileSpool

/** The spools a g-code would print from, to be checked before it prints or changed by hand. */
data class SpoolCheck(
    /** Every filament of the file with the spool it would come from; unused ones are not shown. */
    val rows: List<ResolvedFilamentAssignment>,
    val trays: List<LoadedTray>,
    /** Print asked, because the printer doesn't have the spools the file was sliced for. */
    val printing: Boolean,
    /** False when the g-code itself names the spools, so only slicing again can change them. */
    val canPick: Boolean = true,
)

/**
 * Which spools a finished g-code prints from, however long ago it was sliced (tested without an
 * Android context): the list kept with the file, held against what the printer has loaded now.
 */
object FileSpools {
    fun of(assignments: List<ResolvedFilamentAssignment>): List<FileSpool> =
        assignments.map { FileSpool(it.modelIndex, it.slot.canvasId, it.slot.trayId, it.spoolType, it.spoolColorHex) }

    fun of(
        slots: List<PrintSlot>,
        trays: List<LoadedTray>,
    ): List<FileSpool> =
        slots.map { slot ->
            val tray = trays.firstOrNull { it.canvasId == slot.canvasId && it.trayId == slot.trayId }
            FileSpool(slot.t, slot.canvasId, slot.trayId, tray?.type.orEmpty(), tray?.colorHex)
        }

    /**
     * The spools of a file: the [kept] ones, or for a file from before they were kept the ones its own
     * materials and colours point to. Empty for a one-filament file without a list, which prints from
     * the spool picked in the settings, and for one with the [slotsInGcode], which a guess could get wrong.
     */
    fun ofFile(
        kept: List<FileSpool>,
        stats: GcodeStats?,
        trays: List<LoadedTray>,
        slotsInGcode: Boolean = false,
    ): List<FileSpool> {
        val inOrder = kept.withIndex().all { (i, spool) -> spool.tool == i }
        if (kept.isNotEmpty() && inOrder && (stats?.usedTools?.maxOrNull() ?: 0) < kept.size) return kept
        val filaments = filaments(stats)
        if (filaments.size < 2 || slotsInGcode) return emptyList()
        // The support spool still in the settings beats a guess that can't look at any spool.
        if (trays.isEmpty() && stats?.supportsUseTool1 == true) return emptyList()
        return MultiColourMapping.resolveAssignments(filaments, trays, emptyList()).map {
            FileSpool(it.modelIndex, it.slot.canvasId, it.slot.trayId, it.modelType, it.modelColorHex)
        }
    }

    /**
     * Every filament of the file with the spool it prints from now: its own as long as the printer
     * still has it there (or doesn't say what it has), otherwise the closest one.
     */
    fun assign(
        spools: List<FileSpool>,
        stats: GcodeStats?,
        trays: List<LoadedTray>,
    ): List<ResolvedFilamentAssignment> {
        val sliced = filaments(stats)
        val filaments = spools.map { sliced.getOrNull(it.tool) ?: ModelFilament(it.tool, it.type, it.colorHex.orEmpty()) }
        if (trays.isNotEmpty()) {
            return MultiColourMapping.resolveAssignments(
                modelFilaments = filaments,
                reportedTrays = trays,
                compatiblePresets = emptyList(),
                overrides = spools.filter { it.isIn(trays) }.associate { it.tool to FilamentSlot(it.canvasId, it.trayId) },
            )
        }
        return spools.zip(filaments) { spool, filament ->
            ResolvedFilamentAssignment(
                modelIndex = filament.index,
                modelType = filament.type,
                modelColorHex = filament.colorHex,
                used = filament.used,
                slot = FilamentSlot(spool.canvasId, spool.trayId),
                preset = "",
                spoolColorHex = spool.colorHex ?: filament.colorHex,
                spoolType = spool.type.ifBlank { filament.type },
                matchedTray = null,
            )
        }
    }

    /**
     * True when a filament that prints can't come from its spool any more. A single spool holder
     * leaves nothing to choose, so there a file with one filament is never questioned.
     */
    fun changed(
        spools: List<FileSpool>,
        stats: GcodeStats?,
        trays: List<LoadedTray>,
    ): Boolean {
        val printing = spools.filter { stats?.usedTools?.contains(it.tool) ?: true }
        if (trays.isEmpty() || (trays.size == 1 && printing.size == 1)) return false
        return printing.any { !it.isIn(trays) }
    }

    /** [row] moved to [slot]. */
    fun move(
        row: ResolvedFilamentAssignment,
        slot: FilamentSlot,
        trays: List<LoadedTray>,
    ): ResolvedFilamentAssignment {
        val tray = trays.firstOrNull { it.canvasId == slot.canvasId && it.trayId == slot.trayId }
        return row.copy(
            slot = slot,
            spoolType = tray?.type?.takeIf { it.isNotBlank() } ?: row.modelType,
            spoolColorHex = MultiColourMapping.normalizeHex(tray?.colorHex) ?: row.modelColorHex,
            matchedTray = tray,
        )
    }

    /** What the g-code itself says it was sliced with, one entry per tool. */
    private fun filaments(stats: GcodeStats?): List<ModelFilament> {
        val colours = stats?.filamentColor?.let(GcodePreviewParser::parseColorList).orEmpty()
        val types = stats?.filamentType?.takeIf { it.isNotBlank() }?.split(';').orEmpty()
        return types.mapIndexed { i, type ->
            ModelFilament(
                index = i,
                type = type.trim().trim('"'),
                colorHex = MultiColourMapping.normalizeHex(colours.getOrNull(i)).orEmpty(),
                used = stats?.usedTools?.contains(i) ?: true,
            )
        }
    }

    private fun FileSpool.isIn(trays: List<LoadedTray>): Boolean =
        trays.any {
            it.canvasId == canvasId && it.trayId == trayId &&
                MultiColourMapping.typesCompatible(type, it.type) && sameColour(colorHex, it.colorHex)
        }

    /** A colour that either side doesn't know is no reason to ask. */
    private fun sameColour(
        a: String?,
        b: String?,
    ): Boolean {
        val one = MultiColourMapping.normalizeHex(a) ?: return true
        val other = MultiColourMapping.normalizeHex(b) ?: return true
        return one == other
    }
}
