package world.yemyat.slicepilot.model

/**
 * The files on a plate as one mesh.
 *
 * The preview, the part list, the text tool and the slicer's pose table all work on one
 * [MeshData], so several files are joined into one: file after file, each with its parts in their
 * own order, which is how the slicer loads them too. Copies ([PartCopies]) stay behind the parts
 * of all files.
 */
object PlateMesh {
    /** One file on the plate. */
    class Source(
        /** What its part is called when it holds just one: "Model" says nothing next to another file. */
        val name: String,
        /** The file as it was read. */
        val mesh: MeshData,
        /** The print's filament for each triangle; every file numbers its own filaments differently. */
        val triExtruders: IntArray?,
    )

    /** A plate after a file joined or left. */
    class Change(
        val mesh: MeshData,
        /** The index each part from before has now, or null when it is gone. */
        val moved: List<Int?>,
    )

    /** All [files] as one mesh, without copies. A file on its own stays the mesh it was read as. */
    fun combine(files: List<Source>): MeshData {
        files.singleOrNull()?.let { return it.mesh }
        val meshes = files.map { it.mesh }
        val positions = FloatArray(meshes.sumOf { it.positions.size })
        val normals = FloatArray(meshes.sumOf { it.normals.size })
        val indices = IntArray(meshes.sumOf { it.indices.size })
        val triExtruders = if (files.any { it.triExtruders != null }) IntArray(indices.size / 3) { 1 } else null
        val parts = ArrayList<MeshPart>()
        var vertices = 0
        var corners = 0
        files.forEachIndexed { f, file ->
            val mesh = file.mesh
            mesh.positions.copyInto(positions, vertices * 3)
            mesh.normals.copyInto(normals, vertices * 3)
            for (i in mesh.indices.indices) indices[corners + i] = mesh.indices[i] + vertices
            if (triExtruders != null) file.triExtruders?.copyInto(triExtruders, corners / 3)
            val own = mesh.partsForRendering
            own.mapTo(parts) { part ->
                part.copy(
                    name = if (own.size == 1) file.name else part.name,
                    vertexOffset = part.vertexOffset + vertices,
                    indexOffset = part.indexOffset + corners,
                    file = f,
                )
            }
            vertices += mesh.positions.size / 3
            corners += mesh.indices.size
        }
        return MeshData(
            positions = positions,
            normals = normals,
            indices = indices,
            minX = meshes.minOf { it.minX },
            minY = meshes.minOf { it.minY },
            minZ = meshes.minOf { it.minZ },
            maxX = meshes.maxOf { it.maxX },
            maxY = meshes.maxOf { it.maxY },
            maxZ = meshes.maxOf { it.maxZ },
            parts = parts,
            triExtruders = triExtruders,
        )
    }

    /**
     * The plate with [files] on it, after one joined or left. [before] are the parts it had, and
     * [fileNow] tells which of [files] each file from before is now, or null when it left. Copies
     * stay as long as what they are a copy of does. Parts keep the filament picked for them, by the
     * number it had before.
     */
    fun rebuild(
        before: List<MeshPart>,
        files: List<Source>,
        fileNow: (Int) -> Int?,
    ): Change {
        val mesh = combine(files)
        val own = mesh.partsForRendering
        val moved = arrayOfNulls<Int>(before.size)
        val copies = ArrayList<MeshPart>()
        for ((i, part) in before.withIndex()) {
            if (part.copyOf == null) {
                val now = fileNow(part.file) ?: continue
                val inFile = i - before.indexOfFirst { it.file == part.file }
                moved[i] = own.indexOfFirst { it.file == now } + inFile
            } else {
                val source = moved[part.copyOf] ?: continue
                moved[i] = own.size + copies.size
                copies += own[source].copy(copyOf = source)
            }
        }
        val parts = (own + copies).toMutableList()
        for ((i, part) in before.withIndex()) {
            val now = moved[i] ?: continue
            if (part.filament != null) parts[now] = parts[now].copy(filament = part.filament)
        }
        val asRead = copies.isEmpty() && parts.none { it.filament != null }
        return Change(
            mesh = if (asRead) mesh else mesh.withParts(PartCopies.numbered(parts)),
            moved = moved.toList(),
        )
    }
}
