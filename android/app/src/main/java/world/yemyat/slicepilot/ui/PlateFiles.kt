package world.yemyat.slicepilot.ui

import world.yemyat.slicepilot.model.MeshData
import world.yemyat.slicepilot.model.PlateMesh
import world.yemyat.slicepilot.model.ThreeMFPlate
import java.io.File

/** A model file on the build plate. The first one on it also brings the print settings. */
data class PlateFile(
    val path: String,
    /** The mesh as it was read, with the file's own filament numbers (see [PlateFilaments]). */
    val mesh: MeshData,
    /** The filaments the file lists; null for an STL, or while they have not been read yet. */
    val filaments: ModelFilamentInfo? = null,
    /** The build plates of a multi-plate `.3mf`, in the file's own part numbers. */
    val plates: List<ThreeMFPlate> = emptyList(),
) {
    val name: String get() = File(path).name

    val title: String get() = File(path).nameWithoutExtension
}

/**
 * One filament list for all the files on a plate.
 *
 * Every file numbers its filaments on its own: 2 can be red in one and white in the next. The
 * first multi-colour file keeps its list, and what the other multi-colour files use is fitted in:
 * a filament of the same material and colour is shared, one that is not listed yet goes to the end
 * of the list. A file of a single colour gets no filament of its own - on its own it prints in
 * whatever is loaded - but the match for its colour, or else the first filament in use.
 */
class PlateFilaments(
    files: List<PlateFile>,
) {
    /** The filaments of the print, or null when no file says anything about them. */
    val info: ModelFilamentInfo?

    /** For each file, where in [info] each of its own filaments is, counted from 0. */
    val places: List<IntArray>

    private val coloured: Boolean

    init {
        val infos = files.map { it.filaments }
        val lead = infos.indexOfFirst { it?.isMultiColour == true }
        coloured = lead >= 0
        if (files.size < 2 || !coloured) {
            info = infos.firstNotNullOfOrNull { it }
            places = infos.map { own -> IntArray(own?.filaments?.size ?: 0) { it } }
        } else {
            val list = infos[lead]!!.filaments.toMutableList()
            val first = list.indexOfFirst { it.used }.coerceAtLeast(0)
            val own = arrayOfNulls<IntArray>(files.size)
            own[lead] = IntArray(list.size) { it }
            for ((f, file) in infos.withIndex()) {
                if (f == lead) continue
                own[f] =
                    if (file?.isMultiColour == true) {
                        fitIn(file, list)
                    } else {
                        val colour = file?.usedFilaments?.firstOrNull()
                        val place = list.indexOfFirst { colour != null && it.matches(colour) }.takeIf { it >= 0 } ?: first
                        IntArray((file?.filaments?.size ?: 0).coerceAtLeast(1)) { place }
                    }
            }
            places = own.map { it!! }
            val used = HashSet<Int>()
            for ((f, file) in infos.withIndex()) {
                if (file?.isMultiColour == true) {
                    file.usedFilaments.mapTo(used) { places[f][it.index] }
                } else {
                    used += places[f].first()
                }
            }
            info = ModelFilamentInfo(list.map { it.copy(used = it.index in used) })
        }
    }

    /** What the mesh of the plate is made of: [files], with their triangles in the print's filaments. */
    fun sources(files: List<PlateFile>): List<PlateMesh.Source> =
        files.mapIndexed { f, file ->
            PlateMesh.Source(file.title, file.mesh, if (coloured && files.size > 1) printed(file.mesh, places[f]) else null)
        }

    /**
     * Which filament of [now] each one of this plate is, once the files on it changed; what only a
     * file that is gone used is missing. [fileNow] tells the place each file has now, or null.
     */
    fun movedTo(
        now: PlateFilaments,
        fileNow: (Int) -> Int?,
    ): Map<Int, Int> {
        val moved = HashMap<Int, Int>()
        if (!coloured || !now.coloured) return moved
        places.forEachIndexed { f, before ->
            val after = fileNow(f)?.let { now.places[it] } ?: return@forEachIndexed
            for (i in before.indices) moved.putIfAbsent(before[i], after[i])
        }
        return moved
    }

    /** Fits the filaments [file] uses into [list], adding those it lacks, and returns their places. */
    private fun fitIn(
        file: ModelFilamentInfo,
        list: MutableList<ModelFilament>,
    ): IntArray {
        val places = IntArray(file.filaments.size) { -1 }
        // Two filaments of one file stay two, even when they look the same.
        val taken = HashSet<Int>()
        for (filament in file.usedFilaments) {
            val match = list.indices.firstOrNull { it !in taken && list[it].matches(filament) }
            val place =
                when {
                    match != null -> match
                    list.size < MAX_FILAMENTS -> list.size.also { list += filament.copy(index = it) }
                    else -> list.indices.minBy { list[it].distanceTo(filament) }
                }
            places[filament.index] = place
            taken += place
        }
        val first = places[file.usedFilaments.first().index]
        for (i in places.indices) if (places[i] < 0) places[i] = first
        return places
    }

    private fun printed(
        mesh: MeshData,
        places: IntArray,
    ): IntArray {
        val triangles = mesh.indices.size / 3
        val own = mesh.triExtruders?.takeIf { it.size == triangles }
        // A number the file does not list means its first filament, as it does for the slicer.
        return IntArray(triangles) { t -> (places.getOrNull((own?.get(t) ?: 1) - 1) ?: places[0]) + 1 }
    }

    private fun ModelFilament.matches(other: ModelFilament): Boolean =
        type.trim().equals(other.type.trim(), ignoreCase = true) && colorHex.equals(other.colorHex, ignoreCase = true)

    private fun ModelFilament.distanceTo(other: ModelFilament): Long =
        MultiColourMapping.colorDistanceSq(colorHex, other.colorHex) +
            if (MultiColourMapping.typesCompatible(type, other.type)) 0L else 1_000_000L

    private companion object {
        /** The slicer has no more than this many (EnforcerBlockerType::ExtruderMax). */
        const val MAX_FILAMENTS = 32
    }
}
