//
//  PlateFiles.swift
//
//  Port of `android/app/src/main/java/world/yemyat/slicepilot/ui/PlateFiles.kt`.
//

import Foundation

/// A model file on the build plate. The first one on it also brings the print settings.
public struct PlateFile: Identifiable, Sendable {
    public let id = UUID()
    public var path: String
    /// The mesh as it was read, with the file's own filament numbers (see ``PlateFilaments``).
    public let mesh: MeshData
    /// The filaments the file lists; nil for an STL, or while they have not been read yet.
    public var filaments: ModelFilamentInfo?
    /// The build plates of a multi-plate `.3mf`, in the file's own part numbers.
    public var plates: [ThreeMFPlate]

    public init(path: String, mesh: MeshData, filaments: ModelFilamentInfo? = nil, plates: [ThreeMFPlate] = []) {
        self.path = path
        self.mesh = mesh
        self.filaments = filaments
        self.plates = plates
    }

    public var title: String { URL(fileURLWithPath: path).deletingPathExtension().lastPathComponent }
}

/// One filament list for all the files on a plate.
///
/// Every file numbers its filaments on its own: 2 can be red in one and white in the next. The first
/// multi-colour file keeps its list, and what the other multi-colour files use is fitted in: a filament of
/// the same material and colour is shared, one that is not listed yet goes to the end of the list. A file of
/// a single colour gets no filament of its own - on its own it prints in whatever is loaded - but the match
/// for its colour, or else the first filament in use.
public struct PlateFilaments: Sendable {
    /// The slicer has no more than this many (`EnforcerBlockerType::ExtruderMax`).
    static let maxFilaments = 32

    /// The filaments of the print, or nil when no file says anything about them.
    public let info: ModelFilamentInfo?

    /// For each file, where in ``info`` each of its own filaments is, counted from 0. Files without colours
    /// print in the first one, whatever number they give it.
    public let places: [[Int]]

    private let coloured: Bool

    public init(_ files: [PlateFile]) {
        let infos = files.map(\.filaments)
        let lead = infos.firstIndex { $0?.isMultiColour == true }
        coloured = lead != nil
        guard files.count > 1, let lead, let leading = infos[lead] else {
            info = infos.lazy.compactMap { $0 }.first
            places = infos.map { own in (0..<max(own?.filaments.count ?? 0, 1)).map { lead == nil ? 0 : $0 } }
            return
        }
        var list = leading.filaments
        let first = list.firstIndex { $0.used } ?? 0
        var places: [[Int]] = []
        for (f, file) in infos.enumerated() {
            if f == lead {
                places.append(Array(leading.filaments.indices))
            } else if let file, file.isMultiColour {
                places.append(Self.fit(file, into: &list))
            } else {
                let colour = file?.usedFilaments.first
                let place = colour.flatMap { colour in list.firstIndex { Self.matches($0, colour) } } ?? first
                places.append(Array(repeating: place, count: max(file?.filaments.count ?? 0, 1)))
            }
        }
        var used = Set<Int>()
        for (f, file) in infos.enumerated() {
            if let file, file.isMultiColour {
                used.formUnion(file.usedFilaments.map { places[f][$0.index] })
            } else {
                used.insert(places[f][0])
            }
        }
        self.places = places
        info = ModelFilamentInfo(list.map { Self.filament($0, index: $0.index, used: used.contains($0.index)) })
    }

    /// What the mesh of the plate is made of: `files`, with their triangles in the print's filaments.
    public func sources(_ files: [PlateFile]) -> [PlateMesh.Source] {
        files.enumerated().map { f, file in
            PlateMesh.Source(
                name: file.title,
                mesh: file.mesh,
                triExtruders: coloured && files.count > 1 ? Self.printed(file.mesh, places[f]) : nil
            )
        }
    }

    /// Which filament of `now` each one of this plate is, once the files on it changed; what only a file
    /// that is gone used is missing. `fileNow` tells the place each file has now, or nil.
    public func moved(to now: PlateFilaments, fileNow: (Int) -> Int?) -> [Int: Int] {
        var moved: [Int: Int] = [:]
        guard coloured, now.coloured else { return moved }
        for (f, before) in places.enumerated() {
            guard let after = fileNow(f).map({ now.places[$0] }) else { continue }
            for (i, place) in before.enumerated() where moved[place] == nil { moved[place] = after[i] }
        }
        return moved
    }

    /// Fits the filaments `file` uses into `list`, adding those it lacks, and returns their places.
    private static func fit(_ file: ModelFilamentInfo, into list: inout [ModelFilament]) -> [Int] {
        var places = [Int?](repeating: nil, count: file.filaments.count)
        // Two filaments of one file stay two, even when they look the same.
        var taken = Set<Int>()
        for filament in file.usedFilaments {
            let place: Int
            if let match = list.indices.first(where: { !taken.contains($0) && matches(list[$0], filament) }) {
                place = match
            } else if list.count < maxFilaments {
                place = list.count
                list.append(self.filament(filament, index: place, used: filament.used))
            } else {
                place = nearest(to: filament, in: list)
            }
            places[filament.index] = place
            taken.insert(place)
        }
        let first = places[file.usedFilaments[0].index] ?? 0
        return places.map { $0 ?? first }
    }

    private static func printed(_ mesh: MeshData, _ places: [Int]) -> [Int] {
        let triangles = mesh.indices.count / 3
        // A number the file does not list means its first filament, as it does for the slicer.
        guard let own = mesh.triExtruders, own.count == triangles else {
            return Array(repeating: places[0] + 1, count: triangles)
        }
        return own.map { (places.indices.contains($0 - 1) ? places[$0 - 1] : places[0]) + 1 }
    }

    static func filament(_ from: ModelFilament, index: Int, used: Bool) -> ModelFilament {
        ModelFilament(index: index, type: from.type, colorHex: from.colorHex, preset: from.preset, used: used)
    }

    static func matches(_ a: ModelFilament, _ b: ModelFilament) -> Bool {
        let typeA = a.type.trimmingCharacters(in: .whitespaces)
        let typeB = b.type.trimmingCharacters(in: .whitespaces)
        return typeA.caseInsensitiveCompare(typeB) == .orderedSame
            && a.colorHex.caseInsensitiveCompare(b.colorHex) == .orderedSame
    }

    static func nearest(to filament: ModelFilament, in list: [ModelFilament]) -> Int {
        list.indices.min { distance(list[$0], filament) < distance(list[$1], filament) } ?? 0
    }

    private static func distance(_ a: ModelFilament, _ b: ModelFilament) -> Int {
        MultiColourMapping.colorDistanceSq(a.colorHex, b.colorHex)
            + (MultiColourMapping.typesCompatible(a.type, b.type) ? 0 : 1_000_000)
    }
}
