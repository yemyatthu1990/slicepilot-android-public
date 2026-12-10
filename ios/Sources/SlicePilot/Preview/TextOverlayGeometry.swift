//
//  TextOverlayGeometry.swift
//
//  The text-stamp half of Android `preview/ModelPreviewView.kt`: the pick targets tap-to-place
//  raycasts against (`currentPickTargets`), the default top-face placement (`defaultTopSurfaceHit`),
//  and the posed overlay draws (`rebuildTextOverlays`). Every world matrix comes from
//  `OrbitCamera3D.modelMatrix`, the same one `MetalViewport3D` draws each part with, so a stamp lands
//  exactly where the tap was and moves with its part.
//

import Foundation
import simd
import SliceKit

/// One posed text stamp mesh for the Metal viewport (`OverlayMeshDraw` in `PreviewScene.kt`).
struct TextOverlay3D {
    let id: Int64
    let mesh: MeshData
    /// Changes whenever `mesh` is rebuilt, so the viewport re-uploads only what changed.
    let revision: Int
    let matrix: simd_float4x4
    let color: SIMD3<Float>
    let alpha: Float
    /// Engravings sit a hair above the surface; a depth bias keeps them from z-fighting it.
    let depthBias: Bool
}

enum TextOverlayGeometry {
    // `ModelPreviewView.kt:999-1003`.
    static let engraveColor = SIMD3<Float>(0.18, 0.20, 0.24)
    static let engraveSelectedColor = SIMD3<Float>(0.10, 0.11, 0.14)
    static let engraveOnDarkColor = SIMD3<Float>(0.74, 0.79, 0.86)
    static let embossColor = SIMD3<Float>(0.95, 0.96, 0.98)
    static let embossSelectedColor = SIMD3<Float>(0.98, 0.78, 0.25)

    static func columnMajor(_ m: simd_float4x4) -> [Float] {
        [
            m.columns.0.x, m.columns.0.y, m.columns.0.z, m.columns.0.w,
            m.columns.1.x, m.columns.1.y, m.columns.1.z, m.columns.1.w,
            m.columns.2.x, m.columns.2.y, m.columns.2.z, m.columns.2.w,
            m.columns.3.x, m.columns.3.y, m.columns.3.z, m.columns.3.w,
        ]
    }

    static func simdMatrix(_ a: [Float]) -> simd_float4x4 {
        simd_float4x4(
            SIMD4<Float>(a[0], a[1], a[2], a[3]),
            SIMD4<Float>(a[4], a[5], a[6], a[7]),
            SIMD4<Float>(a[8], a[9], a[10], a[11]),
            SIMD4<Float>(a[12], a[13], a[14], a[15])
        )
    }

    /// True when the viewport poses the model piece by piece (one pose per part).
    private static func isPerPart(_ mesh: MeshData, _ poses: [ModelTransform]?) -> Bool {
        let parts = mesh.partsForRendering
        return parts.count > 1 && (poses?.count ?? 0) == parts.count
    }

    private static func partWorldMatrix(_ part: MeshPart, pose: ModelTransform, volume: PrintVolume) -> simd_float4x4 {
        OrbitCamera3D.modelMatrix(
            for: pose,
            boundsMin: SIMD3<Float>(part.minX, part.minY, part.minZ),
            boundsMax: SIMD3<Float>(part.maxX, part.maxY, part.maxZ),
            plateCenter: SIMD2<Float>(volume.width * 0.5, volume.depth * 0.5)
        )
    }

    /// `currentPickTargets`: each printed part with its own pose, or the whole model as part -1.
    static func pickTargets(
        mesh: MeshData,
        poses: [ModelTransform]?,
        skipped: Set<Int>,
        volume: PrintVolume
    ) -> [MeshRaycaster.PickTarget] {
        let parts = mesh.partsForRendering
        if isPerPart(mesh, poses), let poses {
            return parts.enumerated().compactMap { index, part in
                guard !skipped.contains(index), part.indexCount > 0 else { return nil }
                return MeshRaycaster.PickTarget(
                    partIndex: index,
                    indexOffset: part.indexOffset,
                    indexCount: part.indexCount,
                    pivotX: part.centerX,
                    pivotY: part.centerY,
                    pivotZ: (part.minZ + part.maxZ) / 2,
                    worldMatrix: columnMajor(partWorldMatrix(part, pose: poses[index], volume: volume))
                )
            }
        }
        guard let whole = parts.first else { return [] }
        let pose = poses?.first ?? ModelTransform()
        return [
            MeshRaycaster.PickTarget(
                partIndex: -1,
                indexOffset: 0,
                indexCount: mesh.indices.count,
                pivotX: mesh.centerX,
                pivotY: mesh.centerY,
                pivotZ: mesh.centerZ,
                worldMatrix: columnMajor(partWorldMatrix(whole, pose: pose, volume: volume))
            ),
        ]
    }

    /// `defaultTopSurfaceHit`: a sensible first placement on the top of the active part (or model).
    static func defaultTopSurfaceHit(
        mesh: MeshData,
        poses: [ModelTransform]?,
        skipped: Set<Int>,
        volume: PrintVolume,
        preferredPartIndex: Int = -1
    ) -> SurfaceHit? {
        let targets = pickTargets(mesh: mesh, poses: poses, skipped: skipped, volume: volume)
        guard let first = targets.first else { return nil }
        let target = preferredPartIndex >= 0
            ? (targets.first { $0.partIndex == preferredPartIndex } ?? first)
            : first
        let halves: (Float, Float, Float)
        if isPerPart(mesh, poses), mesh.parts.indices.contains(target.partIndex) {
            let p = mesh.parts[target.partIndex]
            halves = (p.halfX, p.halfY, p.halfZ)
        } else {
            halves = ((mesh.maxX - mesh.minX) / 2, (mesh.maxY - mesh.minY) / 2, (mesh.maxZ - mesh.minZ) / 2)
        }
        return MeshRaycaster.defaultTopPlacement(
            mesh: mesh,
            target: target,
            halfX: halves.0,
            halfY: halves.1,
            halfZ: halves.2
        )
    }

    /// `rebuildTextOverlays`: one posed draw per stamp that has a mesh, coloured like Android.
    static func overlays(
        mesh: MeshData,
        poses: [ModelTransform]?,
        skipped: Set<Int>,
        volume: PrintVolume,
        stamps: [TextStamp],
        meshes: [Int64: MeshData],
        revisions: [Int64: Int],
        selectedId: Int64?,
        modelColorHex: String,
        filamentPaletteHex: [String]
    ) -> [TextOverlay3D] {
        guard !stamps.isEmpty else { return [] }
        let parts = mesh.partsForRendering
        let perPart = isPerPart(mesh, poses)
        let modelColor = ViewportColors.rgb(hex: modelColorHex, fallback: SIMD3<Float>(0.85, 0.31, 0.24))
        let luma = 0.299 * modelColor.x + 0.587 * modelColor.y + 0.114 * modelColor.z
        let darkModel = luma < 0.25
        let palette = filamentPaletteHex.map { ViewportColors.rgb(hex: $0, fallback: embossColor) }

        var out: [TextOverlay3D] = []
        for stamp in stamps {
            guard let stampMesh = meshes[stamp.id] else { continue }
            let objWorld: simd_float4x4
            let pivot: SIMD3<Float>
            if perPart, let poses, parts.indices.contains(stamp.partIndex) {
                if skipped.contains(stamp.partIndex) { continue }
                let part = parts[stamp.partIndex]
                objWorld = partWorldMatrix(part, pose: poses[stamp.partIndex], volume: volume)
                pivot = SIMD3<Float>(part.centerX, part.centerY, (part.minZ + part.maxZ) / 2)
            } else {
                guard let whole = parts.first else { continue }
                objWorld = partWorldMatrix(whole, pose: poses?.first ?? ModelTransform(), volume: volume)
                pivot = SIMD3<Float>(mesh.centerX, mesh.centerY, mesh.centerZ)
            }
            let toRaw = OrbitCamera3D.translation(pivot) * simdMatrix(stamp.localCenteredMatrix())
            let selected = stamp.id == selectedId
            let color: SIMD3<Float>
            if stamp.isEngrave && darkModel {
                color = engraveOnDarkColor
            } else if stamp.isEngrave && selected {
                color = engraveSelectedColor
            } else if stamp.isEngrave {
                color = engraveColor
            } else if stamp.extruder > 0 && palette.indices.contains(stamp.extruder - 1) {
                color = palette[stamp.extruder - 1]
            } else if selected {
                color = embossSelectedColor
            } else {
                color = embossColor
            }
            out.append(TextOverlay3D(
                id: stamp.id,
                mesh: stampMesh,
                revision: revisions[stamp.id] ?? 0,
                matrix: objWorld * toRaw,
                color: color,
                alpha: stamp.isEngrave ? 0.92 : 1,
                depthBias: stamp.isEngrave
            ))
        }
        return out
    }
}
