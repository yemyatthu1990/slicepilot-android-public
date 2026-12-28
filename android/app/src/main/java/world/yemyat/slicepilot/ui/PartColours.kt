package world.yemyat.slicepilot.ui

import world.yemyat.slicepilot.model.MeshData

/** A spool a part can be printed with. */
data class SpoolChoice(
    val slot: FilamentSlot,
    val type: String,
    val colorHex: String,
)

/** The parts of a plate and the filaments they print in. */
data class PlateColours(
    /** Parts the user picked a colour for name their filament ([world.yemyat.slicepilot.model.MeshPart.filament]). */
    val mesh: MeshData,
    val info: ModelFilamentInfo?,
    /** The spools chosen by hand, by filament. */
    val slots: Map<Int, FilamentSlot> = emptyMap(),
)

/**
 * "Print this part in that spool."
 *
 * A picked colour is one more filament of the print, next to the ones the files list. A part that
 * is to print from a spool one of them prints from already shares that filament, so the printer
 * changes no more than it has to. Otherwise the pick takes a number nothing prints with before the
 * list grows: many files bring four filaments and use one, and a printer with four nozzles has no
 * fifth.
 */
object PartColours {
    /** What the files are printed with when they have no colours of their own: the material on print setup. */
    data class Material(
        val filament: ModelFilament,
        val slot: FilamentSlot,
    )

    /**
     * [now] with part [index] printed from [spool], or null when the print has no filament left for
     * it. [files] is what the files list, [text] are the filaments raised text prints in, and
     * [slotsOf] tells which spool each filament prints from.
     */
    fun pick(
        now: PlateColours,
        index: Int,
        spool: SpoolChoice,
        files: ModelFilamentInfo?,
        material: Material,
        text: Set<Int>,
        slotsOf: (PlateColours) -> List<FilamentSlot>,
    ): PlateColours? {
        val base = if (now.info?.isMultiColour == true) now else inOneMaterial(now.mesh, files, material)
        val list = base.info!!.filaments.toMutableList()
        val own = base.mesh.ownFilamentsPerPart()
        val others = base.mesh.withFilament(index, null)
        val kept = own.flatten().toSet() + others.pickedFilaments() + text
        val slots = slotsOf(base)
        val filament =
            kept.sorted().firstOrNull { slots.getOrNull(it) == spool.slot }
                ?: place(ModelFilament(0, spool.type, spool.colorHex, preset = material.filament.preset), list, kept)
                ?: return null
        val picked = filament.takeIf { own[index] != listOf(it) }
        val mesh = base.mesh.withFilament(index, picked)
        return settled(PlateColours(mesh, ModelFilamentInfo(list), base.slots + (filament to spool.slot)), files, text)
    }

    /** [now] with part [index] back in the colours its file has. */
    fun reset(
        now: PlateColours,
        index: Int,
        files: ModelFilamentInfo?,
        text: Set<Int>,
    ): PlateColours = settled(now.copy(mesh = now.mesh.withFilament(index, null)), files, text)

    /**
     * The colours once a file joined or left the plate, and the number each filament has now.
     * [mesh] is the new plate with the parts still naming their filament by its number from before.
     */
    fun afterChange(
        was: PlateColours,
        mesh: MeshData,
        before: PlateFilaments,
        after: PlateFilaments,
        material: Material,
        text: Set<Int>,
        fileNow: (Int) -> Int?,
    ): Pair<PlateColours, Map<Int, Int>> {
        val moved = before.movedTo(after, fileNow).toMutableMap()
        val picked = mesh.pickedFilaments()
        val old = was.info?.filaments.orEmpty()
        if (old.isEmpty() || (picked.isEmpty() && text.all { it in moved })) {
            val slots = was.slots.mapNotNull { (filament, slot) -> moved[filament]?.let { it to slot } }.toMap()
            return PlateColours(mesh, after.info, slots) to moved
        }
        val hadColours = before.info?.isMultiColour == true
        val hasColours = after.info?.isMultiColour == true
        val base = if (hasColours) PlateColours(mesh, after.info) else inOneMaterial(mesh, after.info, material)
        val list = base.info!!.filaments.toMutableList()
        if (!hasColours && !hadColours) {
            moved[0] = 0
            list[0] = old[0]
        }
        val kept = base.mesh.ownFilamentsPerPart().flatten().toMutableSet()
        for (filament in (picked + text.filter { it !in moved }).sorted()) {
            val entry = old.getOrNull(filament) ?: continue
            val place =
                moved[filament]?.takeIf { list[it].matches(entry) }
                    ?: kept.sorted().firstOrNull { list.getOrNull(it)?.matches(entry) == true }
                    ?: place(entry, list, kept)
                    ?: list.indices.minBy { list[it].distanceTo(entry) }
            moved[filament] = place
            kept += place
        }
        val slots =
            base.slots +
                was.slots.entries
                    .sortedBy { it.key }
                    .mapNotNull { (filament, slot) -> moved[filament]?.let { it to slot } }
        val parts = base.mesh.parts.map { part -> part.copy(filament = part.filament?.let { moved[it] }) }
        val now = PlateColours(base.mesh.withParts(parts), ModelFilamentInfo(list), slots)
        return settled(now, after.info, text.mapNotNullTo(HashSet()) { moved[it] }) to moved
    }

    /** A plate whose files print in [material] as a whole, ready for a second colour. */
    private fun inOneMaterial(
        mesh: MeshData,
        files: ModelFilamentInfo?,
        material: Material,
    ): PlateColours {
        val listed = files?.filaments.orEmpty().drop(1)
        return PlateColours(mesh.inOneFilament(), ModelFilamentInfo(listOf(material.filament.copy(index = 0)) + listed), mapOf(0 to material.slot))
    }

    /** Puts [filament] on a number not [kept] for anything else, or at the end. Null when [list] is full. */
    private fun place(
        filament: ModelFilament,
        list: MutableList<ModelFilament>,
        kept: Set<Int>,
    ): Int? {
        val free = list.indices.firstOrNull { it !in kept }
        if (free != null) return free.also { list[it] = filament.copy(index = it) }
        if (list.size >= PlateFilaments.MAX_FILAMENTS) return null
        list += filament.copy(index = list.size)
        return list.lastIndex
    }

    /**
     * [now] without what no part needs any more; just what the [files] say once every pick is
     * undone. A model that is all there is on the plate has no parts to tell apart.
     */
    fun settled(
        now: PlateColours,
        files: ModelFilamentInfo?,
        text: Set<Int>,
    ): PlateColours {
        if (now.mesh.parts.size == 1 && now.mesh.pickedFilaments().isNotEmpty()) {
            return settled(now.copy(mesh = now.mesh.withFilament(0, null)), files, text)
        }
        val own = now.mesh.ownFilamentsPerPart().flatten().toSet()
        val used = now.mesh.filamentsPerPart()?.flatten()?.toSet() ?: own
        val coloured = files?.isMultiColour == true
        val listed = files?.filaments?.size ?: 1
        val undone = if (coloured) now.mesh.pickedFilaments().isEmpty() else used == setOf(0)
        val printed = used + text
        if (undone && text.all { if (coloured) it < listed else it == 0 }) {
            val parts = now.mesh.parts.map { it.copy(filament = null) }
            return PlateColours(
                mesh = now.mesh.withParts(parts),
                info = files,
                slots = if (coloured) now.slots.filterKeys { it in own || it in text } else emptyMap(),
            )
        }
        val size = maxOf(listed, printed.max() + 1)
        val list = now.info!!.filaments.take(size).map { it.copy(used = it.index in printed) }
        return PlateColours(now.mesh, ModelFilamentInfo(list), now.slots.filterKeys { it in printed || it in own })
    }

    private fun MeshData.pickedFilaments(): Set<Int> = parts.mapNotNullTo(HashSet()) { it.filament }

    private fun MeshData.withFilament(
        index: Int,
        filament: Int?,
    ): MeshData = withParts(parts.mapIndexed { i, part -> if (i == index) part.copy(filament = filament) else part })
}
