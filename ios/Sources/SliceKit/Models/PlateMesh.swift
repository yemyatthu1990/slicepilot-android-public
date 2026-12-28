//
//  PlateMesh.swift
//
//  Port of `android/app/src/main/java/world/yemyat/slicepilot/model/PlateMesh.kt`.
//

import Foundation

/// The files on a plate as one mesh.
///
/// The preview, the part list, the text tool and the slicer's pose table all work on one ``MeshData``, so
/// several files are joined into one: file after file, each with its parts in their own order, which is how
/// the slicer loads them too. Copies (``PartCopies``) stay behind the parts of all files.
public enum PlateMesh {
    /// One file on the plate.
    public struct Source: Sendable {
        /// What its part is called when it holds just one: "Model" says nothing next to another file.
        public let name: String
        /// The file as it was read.
        public let mesh: MeshData
        /// The print's filament for each triangle; every file numbers its own filaments differently.
        public let triExtruders: [Int]?

        public init(name: String, mesh: MeshData, triExtruders: [Int]?) {
            self.name = name
            self.mesh = mesh
            self.triExtruders = triExtruders
        }
    }

    /// A plate after a file joined or left.
    public struct Change: Sendable {
        public let mesh: MeshData
        /// The index each part from before has now, or nil when it is gone.
        public let moved: [Int?]

        /// Where part `part` from before is now, or nil when it is gone.
        public func now(_ part: Int) -> Int? { moved.indices.contains(part) ? moved[part] : nil }
    }

    /// All `files` as one mesh, without copies. A file on its own stays the mesh it was read as.
    public static func combine(_ files: [Source]) -> MeshData {
        if files.count == 1 { return files[0].mesh }
        let meshes = files.map(\.mesh)
        let corners = meshes.reduce(0) { $0 + $1.indices.count }
        var positions: [Float] = []
        var normals: [Float] = []
        var indices: [Int] = []
        var triExtruders: [Int]? = files.contains { $0.triExtruders != nil } ? [] : nil
        var parts: [MeshPart] = []
        positions.reserveCapacity(meshes.reduce(0) { $0 + $1.positions.count })
        normals.reserveCapacity(meshes.reduce(0) { $0 + $1.normals.count })
        indices.reserveCapacity(corners)
        triExtruders?.reserveCapacity(corners / 3)
        for (f, file) in files.enumerated() {
            let mesh = file.mesh
            let firstVertex = positions.count / 3
            let firstCorner = indices.count
            positions += mesh.positions
            normals += mesh.normals
            indices += mesh.indices.lazy.map { $0 + firstVertex }
            triExtruders? += file.triExtruders ?? Array(repeating: 1, count: mesh.indices.count / 3)
            let own = mesh.partsForRendering
            parts += own.map { part in
                MeshPart(
                    name: own.count == 1 ? file.name : part.name,
                    vertexOffset: part.vertexOffset + firstVertex,
                    vertexCount: part.vertexCount,
                    indexOffset: part.indexOffset + firstCorner,
                    indexCount: part.indexCount,
                    minX: part.minX, minY: part.minY, minZ: part.minZ,
                    maxX: part.maxX, maxY: part.maxY, maxZ: part.maxZ,
                    file: f
                )
            }
        }
        return MeshData(
            positions: positions,
            normals: normals,
            indices: indices,
            minX: meshes.map(\.minX).min() ?? 0,
            minY: meshes.map(\.minY).min() ?? 0,
            minZ: meshes.map(\.minZ).min() ?? 0,
            maxX: meshes.map(\.maxX).max() ?? 0,
            maxY: meshes.map(\.maxY).max() ?? 0,
            maxZ: meshes.map(\.maxZ).max() ?? 0,
            parts: parts,
            triExtruders: triExtruders
        )
    }

    /// The plate with `files` on it, after one joined or left. `before` are the parts it had, and `fileNow`
    /// tells which of `files` each file from before is now, or nil when it left. Copies stay as long as
    /// what they are a copy of does. Parts keep the filament picked for them, by the number it had before.
    public static func rebuild(_ before: [MeshPart], files: [Source], fileNow: (Int) -> Int?) -> Change {
        let mesh = combine(files)
        let own = mesh.partsForRendering
        var moved = [Int?](repeating: nil, count: before.count)
        var copies: [MeshPart] = []
        for (i, part) in before.enumerated() {
            if let original = part.copyOf {
                guard let source = moved[original] else { continue }
                moved[i] = own.count + copies.count
                var copy = own[source]
                copy.copyOf = source
                copies.append(copy)
            } else if let now = fileNow(part.file),
                      let firstBefore = before.firstIndex(where: { $0.file == part.file }),
                      let firstNow = own.firstIndex(where: { $0.file == now }) {
                moved[i] = firstNow + i - firstBefore
            }
        }
        var parts = own + copies
        for (i, part) in before.enumerated() {
            if let now = moved[i], let filament = part.filament { parts[now].filament = filament }
        }
        let asRead = copies.isEmpty && parts.allSatisfy { $0.filament == nil }
        return Change(
            mesh: asRead ? mesh : mesh.withParts(PartCopies.numbered(parts)),
            moved: moved
        )
    }
}
