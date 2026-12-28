//
//  PartColours.swift
//
//  Port of `android/app/src/main/java/world/yemyat/slicepilot/ui/PartColours.kt`.
//

import Foundation

/// A spool a part can be printed with.
public struct SpoolChoice: Hashable, Sendable {
    public let slot: FilamentSlot
    public let type: String
    public let colorHex: String

    public init(slot: FilamentSlot, type: String, colorHex: String) {
        self.slot = slot
        self.type = type
        self.colorHex = colorHex
    }
}

/// The parts of a plate and the filaments they print in.
public struct PlateColours: Sendable {
    /// Parts the user picked a colour for name their filament (``MeshPart/filament``).
    public var mesh: MeshData
    public var info: ModelFilamentInfo?
    /// The spools chosen by hand, by filament.
    public var slots: [Int: FilamentSlot]

    public init(mesh: MeshData, info: ModelFilamentInfo?, slots: [Int: FilamentSlot] = [:]) {
        self.mesh = mesh
        self.info = info
        self.slots = slots
    }
}

/// "Print this part in that spool."
///
/// A picked colour is one more filament of the print, next to the ones the files list. A part that is to
/// print from a spool one of them prints from already shares that filament, so the printer changes no more
/// than it has to. Otherwise the pick takes a number nothing prints with before the list grows: many files
/// bring four filaments and use one, and a printer with four nozzles has no fifth.
public enum PartColours {
    /// What the files are printed with when they have no colours of their own: the material on print setup.
    public struct Material: Sendable {
        public let filament: ModelFilament
        public let slot: FilamentSlot

        public init(filament: ModelFilament, slot: FilamentSlot) {
            self.filament = filament
            self.slot = slot
        }
    }

    /// `now` with part `index` printed from `spool`, or nil when the print has no filament left for it.
    /// `files` is what the files list, `text` are the filaments raised text prints in, and `slotsOf` tells
    /// which spool each filament prints from.
    public static func pick(
        _ now: PlateColours,
        index: Int,
        spool: SpoolChoice,
        files: ModelFilamentInfo?,
        material: Material,
        text: Set<Int>,
        slotsOf: (PlateColours) -> [FilamentSlot]
    ) -> PlateColours? {
        let base = now.info?.isMultiColour == true ? now : inOneMaterial(now.mesh, files, material)
        var list = base.info?.filaments ?? []
        let own = base.mesh.ownFilamentsPerPart()
        let others = with(base.mesh, index, filament: nil)
        let kept = Set(own.joined()).union(picked(others)).union(text)
        let slots = slotsOf(base)
        let shared = kept.sorted().first { slots.indices.contains($0) && slots[$0] == spool.slot }
        let new = ModelFilament(index: 0, type: spool.type, colorHex: spool.colorHex, preset: material.filament.preset)
        guard let filament = shared ?? place(new, in: &list, keeping: kept) else { return nil }
        let mesh = with(base.mesh, index, filament: own[index] == [filament] ? nil : filament)
        var chosen = base.slots
        chosen[filament] = spool.slot
        return settled(PlateColours(mesh: mesh, info: ModelFilamentInfo(list), slots: chosen), files: files, text: text)
    }

    /// `now` with part `index` back in the colours its file has.
    public static func reset(_ now: PlateColours, index: Int, files: ModelFilamentInfo?, text: Set<Int>) -> PlateColours {
        var next = now
        next.mesh = with(now.mesh, index, filament: nil)
        return settled(next, files: files, text: text)
    }

    /// The colours once a file joined or left the plate, and the number each filament has now. `mesh` is the
    /// new plate with the parts still naming their filament by its number from before.
    public static func afterChange(
        was: PlateColours,
        mesh: MeshData,
        before: PlateFilaments,
        after: PlateFilaments,
        material: Material,
        text: Set<Int>,
        fileNow: (Int) -> Int?
    ) -> (plate: PlateColours, moved: [Int: Int]) {
        var moved = before.moved(to: after, fileNow: fileNow)
        let pickedNow = picked(mesh)
        let old = was.info?.filaments ?? []
        if old.isEmpty || (pickedNow.isEmpty && text.allSatisfy { moved[$0] != nil }) {
            return (PlateColours(mesh: mesh, info: after.info, slots: renumbered(was.slots, moved)), moved)
        }
        let hadColours = before.info?.isMultiColour == true
        let hasColours = after.info?.isMultiColour == true
        let base = hasColours ? PlateColours(mesh: mesh, info: after.info) : inOneMaterial(mesh, after.info, material)
        var list = base.info?.filaments ?? []
        if !hasColours, !hadColours {
            moved[0] = 0
            list[0] = old[0]
        }
        var kept = Set(base.mesh.ownFilamentsPerPart().joined())
        for filament in pickedNow.union(text.filter { moved[$0] == nil }).sorted() where old.indices.contains(filament) {
            let entry = old[filament]
            let known = moved[filament].flatMap { PlateFilaments.matches(list[$0], entry) ? $0 : nil }
            let now = known
                ?? kept.sorted().first { list.indices.contains($0) && PlateFilaments.matches(list[$0], entry) }
                ?? place(entry, in: &list, keeping: kept)
                ?? PlateFilaments.nearest(to: entry, in: list)
            moved[filament] = now
            kept.insert(now)
        }
        let slots = base.slots.merging(renumbered(was.slots, moved)) { $1 }
        let parts = base.mesh.parts.map { part in
            var next = part
            next.filament = part.filament.flatMap { moved[$0] }
            return next
        }
        let now = PlateColours(mesh: base.mesh.withParts(parts), info: ModelFilamentInfo(list), slots: slots)
        return (settled(now, files: after.info, text: Set(text.compactMap { moved[$0] })), moved)
    }

    /// `now` without what no part needs any more; just what the `files` say once every pick is undone. A model
    /// that is all there is on the plate has no parts to tell apart.
    public static func settled(_ now: PlateColours, files: ModelFilamentInfo?, text: Set<Int>) -> PlateColours {
        if now.mesh.parts.count == 1, !picked(now.mesh).isEmpty {
            return reset(now, index: 0, files: files, text: text)
        }
        let own = Set(now.mesh.ownFilamentsPerPart().joined())
        let used = now.mesh.filamentsPerPart().map { Set($0.joined()) } ?? own
        let coloured = files?.isMultiColour == true
        let listed = files?.filaments.count ?? 1
        let undone = coloured ? picked(now.mesh).isEmpty : used == [0]
        let printed = used.union(text)
        if undone, text.allSatisfy({ coloured ? $0 < listed : $0 == 0 }) {
            let parts = now.mesh.parts.map { part in
                var next = part
                next.filament = nil
                return next
            }
            return PlateColours(
                mesh: now.mesh.withParts(parts),
                info: files,
                slots: coloured ? now.slots.filter { own.contains($0.key) || text.contains($0.key) } : [:]
            )
        }
        let size = max(listed, (printed.max() ?? 0) + 1)
        let list = (now.info?.filaments ?? []).prefix(size).map {
            PlateFilaments.filament($0, index: $0.index, used: printed.contains($0.index))
        }
        return PlateColours(
            mesh: now.mesh,
            info: ModelFilamentInfo(list),
            slots: now.slots.filter { printed.contains($0.key) || own.contains($0.key) }
        )
    }

    /// A plate whose files print in `material` as a whole, ready for a second colour.
    private static func inOneMaterial(_ mesh: MeshData, _ files: ModelFilamentInfo?, _ material: Material) -> PlateColours {
        let first = PlateFilaments.filament(material.filament, index: 0, used: true)
        let listed = (files?.filaments ?? []).dropFirst()
        return PlateColours(mesh: mesh.inOneFilament(), info: ModelFilamentInfo([first] + listed), slots: [0: material.slot])
    }

    /// Puts `filament` on a number not `kept` for anything else, or at the end. Nil when `list` is full.
    private static func place(_ filament: ModelFilament, in list: inout [ModelFilament], keeping kept: Set<Int>) -> Int? {
        if let free = list.indices.first(where: { !kept.contains($0) }) {
            list[free] = PlateFilaments.filament(filament, index: free, used: true)
            return free
        }
        guard list.count < PlateFilaments.maxFilaments else { return nil }
        list.append(PlateFilaments.filament(filament, index: list.count, used: true))
        return list.count - 1
    }

    /// Of two filaments that became one, the spool of the later one counts.
    private static func renumbered(_ slots: [Int: FilamentSlot], _ moved: [Int: Int]) -> [Int: FilamentSlot] {
        var now: [Int: FilamentSlot] = [:]
        for (filament, slot) in slots.sorted(by: { $0.key < $1.key }) {
            if let place = moved[filament] { now[place] = slot }
        }
        return now
    }

    private static func picked(_ mesh: MeshData) -> Set<Int> { Set(mesh.parts.compactMap(\.filament)) }

    private static func with(_ mesh: MeshData, _ index: Int, filament: Int?) -> MeshData {
        var parts = mesh.parts
        parts[index].filament = filament
        return mesh.withParts(parts)
    }
}
