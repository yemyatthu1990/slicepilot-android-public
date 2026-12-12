package world.yemyat.slicepilot.preview

import android.opengl.GLES30
import android.opengl.GLSurfaceView
import android.util.Log
import java.nio.ByteBuffer
import java.nio.ByteOrder
import javax.microedition.khronos.egl.EGLConfig
import javax.microedition.khronos.opengles.GL10
import kotlin.math.atan
import kotlin.math.cos
import kotlin.math.max
import kotlin.math.min
import kotlin.math.sin
import kotlin.math.tan

class PreviewRenderer(
    private val scene: PreviewScene,
) : GLSurfaceView.Renderer {
    private class GpuPart(
        val vbo: Int,
        val cumulativeVertices: IntArray,
        val layerCount: Int,
    )

    private class GpuOverlay(
        val geometry: MeshGeometry,
        val vbo: Int,
        val ibo: Int,
        val indexCount: Int,
    )

    private var program = 0
    private var uModel = 0
    private var uViewProj = 0
    private var uColor = 0
    private var uAlpha = 0
    private var uRevealZ = 0
    private var uPlateMin = 0
    private var uPlateMax = 0
    private var uPlateEdge = 0
    private var viewportWidth = 1
    private var viewportHeight = 1

    private var modelVbo = 0
    private var modelIbo = 0
    private var modelIndexCount = 0
    private var uploadedModel: MeshGeometry? = null

    private var plateVbo = 0
    private var uploadedPlate: PlaneGeometry? = null

    private var gpuGcode: List<GpuPart> = emptyList()
    private var uploadedGcode: List<GcodePartGeometry>? = null

    private var gpuOverlays: MutableMap<Long, GpuOverlay> = HashMap()

    private var nozzleVbo = 0
    private var nozzleVertexCount = 0
    private val nozzleMatrix = Mat4.identity()
    private val dimColorScratch = FloatArray(3)

    private val single = IntArray(1)

    // Reused staging buffer for chunked VBO uploads. Only touched on the GL thread.
    private var uploadScratch: ByteBuffer? = null

    override fun onSurfaceCreated(
        gl: GL10?,
        config: EGLConfig?,
    ) {
        GLES30.glEnable(GLES30.GL_DEPTH_TEST)
        GLES30.glDepthFunc(GLES30.GL_LEQUAL)
        GLES30.glDisable(GLES30.GL_CULL_FACE)
        GLES30.glClearColor(0.93f, 0.94f, 0.96f, 1f)
        program = buildProgram()
        if (program != 0) {
            uModel = GLES30.glGetUniformLocation(program, "uModel")
            uViewProj = GLES30.glGetUniformLocation(program, "uViewProj")
            uColor = GLES30.glGetUniformLocation(program, "uColor")
            uAlpha = GLES30.glGetUniformLocation(program, "uAlpha")
            uRevealZ = GLES30.glGetUniformLocation(program, "uRevealZ")
            uPlateMin = GLES30.glGetUniformLocation(program, "uPlateMin")
            uPlateMax = GLES30.glGetUniformLocation(program, "uPlateMax")
            uPlateEdge = GLES30.glGetUniformLocation(program, "uPlateEdge")
        }
        deleteUploads()
    }

    override fun onSurfaceChanged(
        gl: GL10?,
        width: Int,
        height: Int,
    ) {
        viewportWidth = width.coerceAtLeast(1)
        viewportHeight = height.coerceAtLeast(1)
        GLES30.glViewport(0, 0, width, height)
    }

    override fun onDrawFrame(gl: GL10?) {
        if (program == 0) return
        syncUploads()

        val background = scene.background
        GLES30.glClearColor(background[0], background[1], background[2], 1f)
        GLES30.glClear(GLES30.GL_COLOR_BUFFER_BIT or GLES30.GL_DEPTH_BUFFER_BIT or GLES30.GL_STENCIL_BUFFER_BIT)
        GLES30.glUseProgram(program)

        val camera = scene.camera
        val aspect = viewportWidth.toFloat() / viewportHeight.toFloat()
        val radius = if (camera.userZoomed) camera.radius else fitRadius(camera.fitRadius, aspect)
        val near = max(0.05f, radius * 0.01f)
        val far = (radius + camera.fitRadius * 2f) * 4f + 1000f
        val projection = Mat4.perspective(FIELD_OF_VIEW_DEGREES, aspect, near, far)

        val sp = sin(camera.phi)
        val cp = cos(camera.phi)
        val eyeX = camera.targetX + radius * sp * cos(camera.theta)
        val eyeY = camera.targetY + radius * sp * sin(camera.theta)
        val eyeZ = camera.targetZ + radius * cp
        val view =
            Mat4.lookAt(
                eyeX,
                eyeY,
                eyeZ,
                camera.targetX,
                camera.targetY,
                camera.targetZ,
                0f,
                0f,
                1f,
            )
        val viewProjection = Mat4.multiply(projection, view)
        GLES30.glUniformMatrix4fv(uViewProj, 1, false, viewProjection, 0)

        drawModel()
        drawTextOverlays()
        drawGcode()
        drawPlate()

        GLES30.glDisableVertexAttribArray(0)
        GLES30.glDisableVertexAttribArray(1)
        GLES30.glBindBuffer(GLES30.GL_ARRAY_BUFFER, 0)
        GLES30.glBindBuffer(GLES30.GL_ELEMENT_ARRAY_BUFFER, 0)
    }

    private fun syncUploads() {
        val model = scene.model
        if (model !== uploadedModel) {
            if (modelVbo != 0) {
                single[0] = modelVbo
                GLES30.glDeleteBuffers(1, single, 0)
                modelVbo = 0
            }
            if (modelIbo != 0) {
                single[0] = modelIbo
                GLES30.glDeleteBuffers(1, single, 0)
                modelIbo = 0
            }
            modelIndexCount = 0
            if (model != null) {
                try {
                    modelVbo = uploadVertices(model.vertices)
                    modelIbo = uploadIndices(model.indices)
                    modelIndexCount = model.indices.size
                } catch (_: OutOfMemoryError) {
                    Log.w(TAG, "OOM uploading model preview geometry")
                    modelVbo = 0
                    modelIbo = 0
                    modelIndexCount = 0
                }
            }
            uploadedModel = model
        }

        val plate = scene.plate
        if (plate !== uploadedPlate) {
            if (plateVbo != 0) {
                single[0] = plateVbo
                GLES30.glDeleteBuffers(1, single, 0)
                plateVbo = 0
            }
            if (plate != null) {
                plateVbo =
                    try {
                        uploadVertices(plate.vertices)
                    } catch (_: OutOfMemoryError) {
                        Log.w(TAG, "OOM uploading plate geometry")
                        0
                    }
            }
            uploadedPlate = plate
        }

        val gcode = scene.gcode
        if (gcode !== uploadedGcode) {
            for (part in gpuGcode) {
                single[0] = part.vbo
                GLES30.glDeleteBuffers(1, single, 0)
            }
            gpuGcode =
                try {
                    gcode?.map {
                        GpuPart(uploadVertices(it.vertices), it.cumulativeVertices, it.layerCount)
                    } ?: emptyList()
                } catch (_: OutOfMemoryError) {
                    Log.w(TAG, "OOM uploading gcode preview geometry")
                    emptyList()
                }
            uploadedGcode = gcode
        }

        val overlays = scene.textOverlays
        val activeIds = HashSet<Long>(overlays.size)
        for (ov in overlays) {
            activeIds.add(ov.id)
            val existing = gpuOverlays[ov.id]
            if (existing != null && existing.geometry === ov.geometry) continue
            if (existing != null) {
                deleteOverlayBuffers(existing)
            }
            try {
                val vbo = uploadVertices(ov.geometry.vertices)
                val ibo = uploadIndices(ov.geometry.indices)
                gpuOverlays[ov.id] = GpuOverlay(ov.geometry, vbo, ibo, ov.geometry.indices.size)
            } catch (_: OutOfMemoryError) {
                Log.w(TAG, "OOM uploading text overlay geometry")
                gpuOverlays.remove(ov.id)
            }
        }
        val iter = gpuOverlays.entries.iterator()
        while (iter.hasNext()) {
            val entry = iter.next()
            if (entry.key !in activeIds) {
                deleteOverlayBuffers(entry.value)
                iter.remove()
            }
        }
    }

    private fun deleteOverlayBuffers(ov: GpuOverlay) {
        if (ov.vbo != 0) {
            single[0] = ov.vbo
            GLES30.glDeleteBuffers(1, single, 0)
        }
        if (ov.ibo != 0) {
            single[0] = ov.ibo
            GLES30.glDeleteBuffers(1, single, 0)
        }
    }

    private fun drawTextOverlays() {
        val overlays = scene.textOverlays
        if (overlays.isEmpty()) return
        GLES30.glUniform1f(uRevealZ, revealZ())
        GLES30.glUniform1f(uPlateEdge, 0f)
        for (ov in overlays) {
            val gpu = gpuOverlays[ov.id] ?: continue
            if (gpu.vbo == 0 || gpu.ibo == 0 || gpu.indexCount == 0) continue
            bindVertexLayout(gpu.vbo)
            GLES30.glBindBuffer(GLES30.GL_ELEMENT_ARRAY_BUFFER, gpu.ibo)
            GLES30.glUniformMatrix4fv(uModel, 1, false, ov.matrix, 0)
            setColor(ov.color)
            GLES30.glUniform1f(uAlpha, ov.alpha)
            if (ov.polygonOffset) {
                GLES30.glEnable(GLES30.GL_POLYGON_OFFSET_FILL)
                GLES30.glPolygonOffset(-2.0f, -2.0f)
            }
            if (ov.alpha < 0.999f) {
                GLES30.glEnable(GLES30.GL_BLEND)
                GLES30.glBlendFunc(GLES30.GL_SRC_ALPHA, GLES30.GL_ONE_MINUS_SRC_ALPHA)
            }
            GLES30.glDrawElements(GLES30.GL_TRIANGLES, gpu.indexCount, GLES30.GL_UNSIGNED_INT, 0)
            if (ov.alpha < 0.999f) {
                GLES30.glDisable(GLES30.GL_BLEND)
            }
            if (ov.polygonOffset) {
                GLES30.glDisable(GLES30.GL_POLYGON_OFFSET_FILL)
            }
        }
    }

    private fun drawPlate() {
        val plate = uploadedPlate ?: return
        if (plateVbo == 0) return
        bindVertexLayout(plateVbo)
        GLES30.glUniformMatrix4fv(uModel, 1, false, IDENTITY, 0)
        GLES30.glUniform1f(uRevealZ, NO_CLIP)
        GLES30.glUniform1f(uAlpha, PLATE_ALPHA)
        GLES30.glUniform2f(uPlateMin, plate.minX, plate.minY)
        GLES30.glUniform2f(uPlateMax, plate.maxX, plate.maxY)
        GLES30.glUniform1f(uPlateEdge, max(1.5f, min(plate.maxX - plate.minX, plate.maxY - plate.minY) * 0.0075f))
        GLES30.glUniform3f(uColor, scene.plateColor[0], scene.plateColor[1], scene.plateColor[2])
        GLES30.glEnable(GLES30.GL_BLEND)
        GLES30.glBlendFunc(GLES30.GL_SRC_ALPHA, GLES30.GL_ONE_MINUS_SRC_ALPHA)
        GLES30.glDepthMask(false)
        GLES30.glDrawArrays(GLES30.GL_TRIANGLES, 0, plate.vertices.size / 6)
        GLES30.glDepthMask(true)
        GLES30.glDisable(GLES30.GL_BLEND)
    }

    private fun drawModel() {
        if (uploadedModel == null) return
        if (modelVbo == 0 || modelIbo == 0 || modelIndexCount == 0) return
        bindVertexLayout(modelVbo)
        GLES30.glUniform1f(uRevealZ, revealZ())
        GLES30.glUniform1f(uAlpha, 1f)
        GLES30.glUniform1f(uPlateEdge, 0f)
        GLES30.glBindBuffer(GLES30.GL_ELEMENT_ARRAY_BUFFER, modelIbo)

        val parts = scene.partDraws
        if (parts.isEmpty()) {
            // One anonymous piece (every single-part file, and every file before pieces):
            // the whole index buffer with the model's single transform, optionally split by
            // filament colour group for multi-colour 3MF models.
            GLES30.glUniformMatrix4fv(uModel, 1, false, scene.transform, 0)
            val groups = scene.modelGroups
            if (groups != null) {
                for (g in groups) {
                    if (g.count <= 0) continue
                    setColor(g.color)
                    GLES30.glDrawElements(GLES30.GL_TRIANGLES, g.count, GLES30.GL_UNSIGNED_INT, g.offset * 4)
                }
            } else {
                setColor(scene.modelColor)
                GLES30.glDrawElements(GLES30.GL_TRIANGLES, modelIndexCount, GLES30.GL_UNSIGNED_INT, 0)
            }
            return
        }
        // Posed pieces: one draw per range of the shared index buffer, each with its own
        // matrix. A piece the user rotated moves alone, a piece they unticked is simply not
        // drawn, and the vertex buffers stay shared by every piece.
        var anyOutline = false
        for (part in parts) {
            if (part.indexCount <= 0) continue
            // The picked piece is painted differently; the rest keep the filament colour.
            setColor(part.color ?: scene.modelColor)
            GLES30.glUniformMatrix4fv(uModel, 1, false, part.matrix, 0)
            val outlined = part.outlineMatrix != null
            if (outlined) {
                // Mark the outlined piece's visible pixels so its outline stays outside it.
                anyOutline = true
                GLES30.glEnable(GLES30.GL_STENCIL_TEST)
                GLES30.glStencilMask(0xFF)
                GLES30.glStencilFunc(GLES30.GL_ALWAYS, 1, 0xFF)
                GLES30.glStencilOp(GLES30.GL_KEEP, GLES30.GL_KEEP, GLES30.GL_REPLACE)
            }
            // Indices are 4-byte unsigned ints, so the range's byte offset is offset * 4.
            GLES30.glDrawElements(
                GLES30.GL_TRIANGLES,
                part.indexCount,
                GLES30.GL_UNSIGNED_INT,
                part.indexOffset * 4,
            )
            if (outlined) GLES30.glDisable(GLES30.GL_STENCIL_TEST)
        }
        if (!anyOutline) return
        // Outline pass: the enlarged piece in gold, only where the piece itself did not draw.
        // Depth testing hides it behind nearer pieces, and it writes depth so the translucent
        // plate drawn afterwards does not wash the gold out.
        GLES30.glEnable(GLES30.GL_STENCIL_TEST)
        GLES30.glStencilMask(0x00)
        GLES30.glStencilFunc(GLES30.GL_NOTEQUAL, 1, 0xFF)
        setColor(PreviewGeometry.SELECTED_PART_COLOR)
        for (part in parts) {
            val outline = part.outlineMatrix ?: continue
            if (part.indexCount <= 0) continue
            GLES30.glUniformMatrix4fv(uModel, 1, false, outline, 0)
            GLES30.glDrawElements(
                GLES30.GL_TRIANGLES,
                part.indexCount,
                GLES30.GL_UNSIGNED_INT,
                part.indexOffset * 4,
            )
        }
        GLES30.glStencilMask(0xFF)
        GLES30.glDisable(GLES30.GL_STENCIL_TEST)
    }

    private fun drawGcode() {
        val parts = uploadedGcode ?: return
        if (gpuGcode.isEmpty() || parts.isEmpty()) return
        val layers = scene.visibleLayers
        val colorMode = scene.gcodeColorMode
        val hidden = scene.hiddenGcodeParts
        val showTravel = scene.showTravelMoves
        val isolateLayer = scene.currentLayerOnly
        val moveFraction = scene.layerMoveFraction.coerceIn(0f, 1f)
        val scrubbingLayer = moveFraction < 0.999f

        GLES30.glUniformMatrix4fv(uModel, 1, false, IDENTITY, 0)
        GLES30.glUniform1f(uRevealZ, NO_CLIP)
        GLES30.glUniform1f(uAlpha, 1f)
        GLES30.glUniform1f(uPlateEdge, 0f)

        if (!scrubbingLayer) {
            for (i in parts.indices) {
                val part = parts[i]
                val gpu = gpuGcode[i]
                if (gpu.vbo == 0) continue
                val n = layers.coerceIn(0, part.layerCount)
                if (n <= 0) continue
                if (part.isLines) {
                    if (!showTravel) continue
                    val start = part.cumulativeVertices[n - 1]
                    val count = part.cumulativeVertices[n] - start
                    if (count <= 0) continue
                    bindPositionOnlyLayout(gpu.vbo)
                    setColor(part.color)
                    GLES30.glLineWidth(TRAVEL_LINE_WIDTH)
                    GLES30.glDrawArrays(GLES30.GL_LINES, start, count)
                    continue
                }
                if (part.part in hidden) continue
                val start = if (isolateLayer) part.cumulativeVertices[n - 1] else 0
                val count = part.cumulativeVertices[n] - start
                if (count <= 0) continue
                bindPositionOnlyLayout(gpu.vbo)
                setColor(colorForMode(part, colorMode))
                GLES30.glDrawArrays(GLES30.GL_TRIANGLES, start, count)
            }
            return
        }

        // Within-layer nozzle-path scrubbing mode:
        // 1) Draw layers below the active layer dimmed (unless "This layer only" is active).
        val activeLayerIdx = (layers - 1).coerceAtLeast(0)
        if (!isolateLayer && activeLayerIdx > 0) {
            for (i in parts.indices) {
                val part = parts[i]
                if (part.isLines || part.part in hidden) continue
                val gpu = gpuGcode[i]
                if (gpu.vbo == 0) continue
                val n = activeLayerIdx.coerceIn(0, part.layerCount)
                val count = part.cumulativeVertices[n]
                if (count <= 0) continue
                bindPositionOnlyLayout(gpu.vbo)
                val base = colorForMode(part, colorMode)
                dimColorScratch[0] = base[0] * 0.45f + 0.16f
                dimColorScratch[1] = base[1] * 0.45f + 0.16f
                dimColorScratch[2] = base[2] * 0.45f + 0.16f
                setColor(dimColorScratch)
                GLES30.glDrawArrays(GLES30.GL_TRIANGLES, 0, count)
            }
        }

        // 2) Draw the active layer in exact chronological nozzle order up to `moveFraction`.
        val runs = scene.gcodeLayerRuns.getOrNull(activeLayerIdx)
        var tipX = Float.NaN
        var tipY = Float.NaN
        var tipZ = Float.NaN
        if (runs != null && runs.isNotEmpty()) {
            var totalVerts = 0
            for (r in runs) {
                if (r.part !in hidden) totalVerts += r.vertexCount
            }
            var remaining = ((totalVerts * moveFraction).toInt() / 18) * 18
            if (remaining <= 0 && moveFraction > 0f && totalVerts >= 18) remaining = 18
            for (r in runs) {
                if (remaining <= 0) break
                if (r.part in hidden) continue
                val part = parts.getOrNull(r.partIndex) ?: continue
                val gpu = gpuGcode.getOrNull(r.partIndex) ?: continue
                if (gpu.vbo == 0) continue
                val drawCount = min(r.vertexCount, remaining)
                if (drawCount <= 0) continue
                bindPositionOnlyLayout(gpu.vbo)
                setColor(colorForMode(part, colorMode))
                GLES30.glDrawArrays(GLES30.GL_TRIANGLES, r.vboVertexOffset, drawCount)
                remaining -= drawCount
                if (remaining <= 0 && drawCount >= 18) {
                    val segFloatBase = (r.vboVertexOffset + drawCount - 18) * 3
                    val v = part.vertices
                    if (segFloatBase + 14 < v.size) {
                        tipX = (v[segFloatBase + 6] + v[segFloatBase + 12]) * 0.5f
                        tipY = (v[segFloatBase + 7] + v[segFloatBase + 13]) * 0.5f
                        tipZ = (v[segFloatBase + 8] + v[segFloatBase + 14]) * 0.5f
                    }
                }
            }
        }

        // 3) Optionally overlay active layer's travel moves.
        if (showTravel) {
            for (i in parts.indices) {
                val part = parts[i]
                if (!part.isLines) continue
                val gpu = gpuGcode[i]
                if (gpu.vbo == 0) continue
                val n = layers.coerceIn(0, part.layerCount)
                if (n <= 0) continue
                val start = part.cumulativeVertices[n - 1]
                val count = part.cumulativeVertices[n] - start
                if (count <= 0) continue
                bindPositionOnlyLayout(gpu.vbo)
                setColor(part.color)
                GLES30.glLineWidth(TRAVEL_LINE_WIDTH)
                GLES30.glDrawArrays(GLES30.GL_LINES, start, count)
            }
        }

        // 4) Draw a bright 3D nozzle tip indicator at the active extrusion endpoint.
        if (!tipX.isNaN() && !tipY.isNaN() && !tipZ.isNaN()) {
            drawNozzleMarker(tipX, tipY, tipZ)
        }
    }

    private fun drawNozzleMarker(
        x: Float,
        y: Float,
        z: Float,
    ) {
        if (nozzleVbo == 0) {
            val verts = PreviewGeometry.nozzleMarkerVertices()
            nozzleVbo = uploadVertices(verts)
            nozzleVertexCount = verts.size / 3
        }
        if (nozzleVbo == 0 || nozzleVertexCount <= 0) return
        nozzleMatrix[12] = x
        nozzleMatrix[13] = y
        nozzleMatrix[14] = z
        GLES30.glUniformMatrix4fv(uModel, 1, false, nozzleMatrix, 0)
        bindPositionOnlyLayout(nozzleVbo)
        setColor(PreviewGeometry.SELECTED_PART_COLOR)
        GLES30.glDrawArrays(GLES30.GL_TRIANGLES, 0, nozzleVertexCount)
        GLES30.glUniformMatrix4fv(uModel, 1, false, IDENTITY, 0)
    }

    private fun colorForMode(
        part: GcodePartGeometry,
        mode: GcodeColorMode,
    ): FloatArray =
        when (mode) {
            GcodeColorMode.FILAMENT -> part.color
            GcodeColorMode.LINE_TYPE -> part.lineTypeColor
            GcodeColorMode.SPEED -> part.speedColor
        }

    private fun revealZ(): Float {
        if (!scene.revealEnabled) return NO_CLIP
        val minZ = scene.revealMinZ
        return minZ + scene.revealFraction.coerceIn(0f, 1f) * (scene.revealMaxZ - minZ)
    }

    private fun bindVertexLayout(vbo: Int) {
        GLES30.glBindBuffer(GLES30.GL_ARRAY_BUFFER, vbo)
        GLES30.glEnableVertexAttribArray(0)
        GLES30.glVertexAttribPointer(0, 3, GLES30.GL_FLOAT, false, STRIDE_BYTES, 0)
        GLES30.glEnableVertexAttribArray(1)
        GLES30.glVertexAttribPointer(1, 3, GLES30.GL_FLOAT, false, STRIDE_BYTES, NORMAL_OFFSET_BYTES)
    }

    private fun bindPositionOnlyLayout(vbo: Int) {
        GLES30.glBindBuffer(GLES30.GL_ARRAY_BUFFER, vbo)
        GLES30.glEnableVertexAttribArray(0)
        GLES30.glVertexAttribPointer(0, 3, GLES30.GL_FLOAT, false, POSITION_STRIDE_BYTES, 0)
        GLES30.glDisableVertexAttribArray(1)
        // Zero normal signals the fragment shader to derive the geometric face normal
        // via dFdx/dFdy(vWorldPos), giving position-only G-code ribbons full 3D shading
        // without doubling VBO memory.
        GLES30.glVertexAttrib3f(1, 0f, 0f, 0f)
    }

    private fun setColor(color: FloatArray) {
        GLES30.glUniform3f(uColor, color[0], color[1], color[2])
    }

    private fun fitRadius(
        fitMaxRadius: Float,
        aspect: Float,
    ): Float {
        val fovV = Math.toRadians(FIELD_OF_VIEW_DEGREES.toDouble())
        val fovH = 2.0 * atan(tan(fovV / 2.0) * aspect)
        val fovFit = min(fovV, fovH)
        return max(1f, fitMaxRadius / sin(fovFit / 2.0).toFloat() * FIT_MARGIN)
    }

    private fun uploadVertices(data: FloatArray): Int {
        val target = GLES30.GL_ARRAY_BUFFER
        val id = beginUpload(target, data.size * 4)
        val buffer = scratch()
        var offset = 0
        while (offset < data.size) {
            val n = minOf(data.size - offset, UPLOAD_CHUNK_FLOATS)
            buffer.clear()
            buffer.asFloatBuffer().put(data, offset, n)
            buffer.limit(n * 4)
            buffer.position(0)
            GLES30.glBufferSubData(target, offset * 4, n * 4, buffer)
            offset += n
        }
        GLES30.glBindBuffer(target, 0)
        return id
    }

    private fun uploadIndices(indices: IntArray): Int {
        val target = GLES30.GL_ELEMENT_ARRAY_BUFFER
        val id = beginUpload(target, indices.size * 4)
        val buffer = scratch()
        var offset = 0
        while (offset < indices.size) {
            val n = minOf(indices.size - offset, UPLOAD_CHUNK_FLOATS)
            buffer.clear()
            buffer.asIntBuffer().put(indices, offset, n)
            buffer.limit(n * 4)
            buffer.position(0)
            GLES30.glBufferSubData(target, offset * 4, n * 4, buffer)
            offset += n
        }
        GLES30.glBindBuffer(target, 0)
        return id
    }

    /**
     * Returns the shared staging buffer, allocated once on the GL thread with a
     * fixed size independent of the mesh.
     */
    private fun scratch(): ByteBuffer {
        var buffer = uploadScratch
        if (buffer == null) {
            buffer = ByteBuffer.allocateDirect(UPLOAD_CHUNK_BYTES).order(ByteOrder.nativeOrder()) as ByteBuffer
            uploadScratch = buffer
        }
        return buffer
    }

    /**
     * Allocates the VBO storage first, so the data can be streamed in chunks.
     * Uploading the whole mesh through one direct allocation (on top of the
     * source FloatArray) pushed large previews past the 256 MB heap footprint
     * limit and OOM-crashed the GL thread.
     */
    private fun beginUpload(
        target: Int,
        totalBytes: Int,
    ): Int {
        GLES30.glGenBuffers(1, single, 0)
        val id = single[0]
        GLES30.glBindBuffer(target, id)
        GLES30.glBufferData(target, totalBytes, null, GLES30.GL_STATIC_DRAW)
        return id
    }

    private fun deleteUploads() {
        if (modelVbo != 0) {
            single[0] = modelVbo
            GLES30.glDeleteBuffers(1, single, 0)
            modelVbo = 0
        }
        if (modelIbo != 0) {
            single[0] = modelIbo
            GLES30.glDeleteBuffers(1, single, 0)
            modelIbo = 0
        }
        if (plateVbo != 0) {
            single[0] = plateVbo
            GLES30.glDeleteBuffers(1, single, 0)
            plateVbo = 0
        }
        for (part in gpuGcode) {
            single[0] = part.vbo
            GLES30.glDeleteBuffers(1, single, 0)
        }
        for (ov in gpuOverlays.values) {
            deleteOverlayBuffers(ov)
        }
        gpuOverlays.clear()
        if (nozzleVbo != 0) {
            single[0] = nozzleVbo
            GLES30.glDeleteBuffers(1, single, 0)
            nozzleVbo = 0
            nozzleVertexCount = 0
        }
        gpuGcode = emptyList()
        uploadedModel = null
        uploadedPlate = null
        uploadedGcode = null
        modelIndexCount = 0
    }

    private fun buildProgram(): Int {
        val vertex = compileShader(GLES30.GL_VERTEX_SHADER, Shaders.VERTEX)
        val fragment = compileShader(GLES30.GL_FRAGMENT_SHADER, Shaders.FRAGMENT)
        if (vertex == 0 || fragment == 0) {
            if (vertex != 0) GLES30.glDeleteShader(vertex)
            if (fragment != 0) GLES30.glDeleteShader(fragment)
            return 0
        }
        val program = GLES30.glCreateProgram()
        GLES30.glAttachShader(program, vertex)
        GLES30.glAttachShader(program, fragment)
        GLES30.glLinkProgram(program)
        GLES30.glDeleteShader(vertex)
        GLES30.glDeleteShader(fragment)
        val status = IntArray(1)
        GLES30.glGetProgramiv(program, GLES30.GL_LINK_STATUS, status, 0)
        if (status[0] != GLES30.GL_TRUE) {
            Log.e(TAG, "Program link failed: ${GLES30.glGetProgramInfoLog(program)}")
            GLES30.glDeleteProgram(program)
            return 0
        }
        return program
    }

    private fun compileShader(
        type: Int,
        source: String,
    ): Int {
        val shader = GLES30.glCreateShader(type)
        GLES30.glShaderSource(shader, source)
        GLES30.glCompileShader(shader)
        val status = IntArray(1)
        GLES30.glGetShaderiv(shader, GLES30.GL_COMPILE_STATUS, status, 0)
        if (status[0] != GLES30.GL_TRUE) {
            Log.e(TAG, "Shader compile failed: ${GLES30.glGetShaderInfoLog(shader)}")
            GLES30.glDeleteShader(shader)
            return 0
        }
        return shader
    }

    companion object {
        private const val TAG = "PreviewRenderer"
        private const val FIELD_OF_VIEW_DEGREES = 40f
        private const val FIT_MARGIN = 1.25f
        private const val STRIDE_BYTES = 24
        private const val POSITION_STRIDE_BYTES = 12
        private const val NORMAL_OFFSET_BYTES = 12
        private const val UPLOAD_CHUNK_FLOATS = 1 shl 18 // 1 MB staging chunks
        private const val UPLOAD_CHUNK_BYTES = UPLOAD_CHUNK_FLOATS * 4
        private const val NO_CLIP = 1.0e9f
        private const val PLATE_ALPHA = 0.5f
        private const val TRAVEL_LINE_WIDTH = 2.5f
        private val IDENTITY = Mat4.identity()
    }
}
