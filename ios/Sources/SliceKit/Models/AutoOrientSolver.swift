//
//  AutoOrientSolver.swift
//
//  Port of `android/app/src/main/java/world/yemyat/slicepilot/preview/AutoOrientSolver.kt`.
//  Finds the best printable build-plate orientation by scoring the 6 cardinal axes plus the
//  mesh's largest coplanar face clusters by bed contact area, 45° overhang area, and Z height.
//

import Foundation

public struct AutoOrientResult: Hashable, Sendable {
    public let rotX: Float
    public let rotY: Float
    public let rotZ: Float
    public let contactAreaMm2: Float
    public let overhangAreaMm2: Float

    public init(rotX: Float, rotY: Float, rotZ: Float, contactAreaMm2: Float, overhangAreaMm2: Float) {
        self.rotX = rotX
        self.rotY = rotY
        self.rotZ = rotZ
        self.contactAreaMm2 = contactAreaMm2
        self.overhangAreaMm2 = overhangAreaMm2
    }
}

public enum AutoOrientSolver {
    private static let maxSampledTris = 12_000
    private static let topClusterCandidates = 10
    private static let bedToleranceMm: Float = 0.6
    private static let flatDownCos: Float = -0.985
    private static let overhang45Cos: Float = -0.70710677

    public static func eulerForDownNormal(ux: Float, uy: Float, uz: Float) -> (rotX: Float, rotY: Float) {
        let len = (ux * ux + uy * uy + uz * uz).squareRoot()
        guard len >= 1e-6 else { return (0, 0) }
        let nx = min(max(ux / len, -1), 1)
        let ny = min(max(uy / len, -1), 1)
        let nz = min(max(uz / len, -1), 1)
        let ryDeg = Float(asin(Double(nx)) * 180.0 / .pi)
        let rxDeg: Float = abs(nx) > 0.9998
            ? 0
            : Float(atan2(Double(-ny), Double(-nz)) * 180.0 / .pi)
        return (snapAngle(normalizeAngle(rxDeg)), snapAngle(normalizeAngle(ryDeg)))
    }

    private static func normalizeAngle(_ deg: Float) -> Float {
        let r = deg.truncatingRemainder(dividingBy: 360)
        return r < 0 ? r + 360 : (r == -0 ? 0 : r)
    }

    private static func snapAngle(_ deg: Float) -> Float {
        let nearest = (deg / 90.0).rounded() * 90.0
        let diff = abs(deg - nearest)
        let wrappedDiff = min(diff, abs(diff - 360.0))
        return wrappedDiff <= 0.5 ? normalizeAngle(nearest) : deg
    }

    public static func solve(
        mesh: MeshData,
        partIndex: Int? = nil,
        currentTransform: ModelTransform = ModelTransform()
    ) -> AutoOrientResult? {
        let pos = mesh.positions
        let idx = mesh.indices
        guard !pos.isEmpty, idx.count >= 3 else { return nil }

        let part: MeshPart? = partIndex.flatMap { i in
            mesh.parts.indices.contains(i) ? mesh.parts[i] : nil
        }
        let start = min(max(part?.indexOffset ?? 0, 0), idx.count)
        let end = min(max(part.map { $0.indexOffset + $0.indexCount } ?? idx.count, start), idx.count)
        let triCount = (end - start) / 3
        guard triCount > 0 else { return nil }

        let strideStep = max(1, triCount / maxSampledTris)
        let sx = ModelTransform.clampScale(currentTransform.scaleX)
        let sy = ModelTransform.clampScale(currentTransform.scaleY)
        let sz = ModelTransform.clampScale(currentTransform.scaleZ)

        let cap = (triCount + strideStep - 1) / strideStep
        var triNx = [Float](); triNx.reserveCapacity(cap)
        var triNy = [Float](); triNy.reserveCapacity(cap)
        var triNz = [Float](); triNz.reserveCapacity(cap)
        var triArea = [Float](); triArea.reserveCapacity(cap)
        var triV0x = [Float](); triV0x.reserveCapacity(cap)
        var triV0y = [Float](); triV0y.reserveCapacity(cap)
        var triV0z = [Float](); triV0z.reserveCapacity(cap)
        var triV1x = [Float](); triV1x.reserveCapacity(cap)
        var triV1y = [Float](); triV1y.reserveCapacity(cap)
        var triV1z = [Float](); triV1z.reserveCapacity(cap)
        var triV2x = [Float](); triV2x.reserveCapacity(cap)
        var triV2y = [Float](); triV2y.reserveCapacity(cap)
        var triV2z = [Float](); triV2z.reserveCapacity(cap)

        struct Bin {
            var sumX: Float = 0
            var sumY: Float = 0
            var sumZ: Float = 0
            var area: Float = 0
        }
        var bins: [Int: Bin] = [:]
        var totalArea: Float = 0

        var t = 0
        while t < triCount {
            let base = start + t * 3
            t += strideStep
            let i0 = idx[base] * 3
            let i1 = idx[base + 1] * 3
            let i2 = idx[base + 2] * 3
            guard i0 >= 0, i0 + 2 < pos.count,
                  i1 >= 0, i1 + 2 < pos.count,
                  i2 >= 0, i2 + 2 < pos.count
            else { continue }

            let x0 = pos[i0] * sx, y0 = pos[i0 + 1] * sy, z0 = pos[i0 + 2] * sz
            let x1 = pos[i1] * sx, y1 = pos[i1 + 1] * sy, z1 = pos[i1 + 2] * sz
            let x2 = pos[i2] * sx, y2 = pos[i2 + 1] * sy, z2 = pos[i2 + 2] * sz
            guard x0.isFinite && y0.isFinite && z0.isFinite &&
                  x1.isFinite && y1.isFinite && z1.isFinite &&
                  x2.isFinite && y2.isFinite && z2.isFinite
            else { continue }

            let e1x = x1 - x0, e1y = y1 - y0, e1z = z1 - z0
            let e2x = x2 - x0, e2y = y2 - y0, e2z = z2 - z0
            let cx = e1y * e2z - e1z * e2y
            let cy = e1z * e2x - e1x * e2z
            let cz = e1x * e2y - e1y * e2x
            let len = (cx * cx + cy * cy + cz * cz).squareRoot()
            guard len > 1e-6, len.isFinite else { continue }

            let area = 0.5 * len
            let nx = cx / len, ny = cy / len, nz = cz / len
            triNx.append(nx); triNy.append(ny); triNz.append(nz)
            triArea.append(area)
            triV0x.append(x0); triV0y.append(y0); triV0z.append(z0)
            triV1x.append(x1); triV1y.append(y1); triV1z.append(z1)
            triV2x.append(x2); triV2y.append(y2); triV2z.append(z2)
            totalArea += area

            let qx = Int((nx * 10).rounded()) + 16
            let qy = Int((ny * 10).rounded()) + 16
            let qz = Int((nz * 10).rounded()) + 16
            let key = (qx << 12) | (qy << 6) | qz
            var b = bins[key] ?? Bin()
            b.sumX += nx * area
            b.sumY += ny * area
            b.sumZ += nz * area
            b.area += area
            bins[key] = b
        }

        let nTris = triArea.count
        guard nTris > 0, totalArea > 0 else { return nil }

        var candidates: [(Float, Float, Float)] = []
        func addCandidate(_ x: Float, _ y: Float, _ z: Float) {
            let l = (x * x + y * y + z * z).squareRoot()
            guard l >= 1e-5 else { return }
            let ux = x / l, uy = y / l, uz = z / l
            if candidates.contains(where: { $0.0 * ux + $0.1 * uy + $0.2 * uz > 0.9985 }) { return }
            candidates.append((ux, uy, uz))
        }

        addCandidate(0, 0, -1)
        addCandidate(0, 0, 1)
        addCandidate(0, -1, 0)
        addCandidate(0, 1, 0)
        addCandidate(-1, 0, 0)
        addCandidate(1, 0, 0)

        for b in bins.values.sorted(by: { $0.area > $1.area }).prefix(topClusterCandidates) {
            addCandidate(b.sumX, b.sumY, b.sumZ)
        }

        let curMat = ModelTransform(rotX: currentTransform.rotX, rotY: currentTransform.rotY, rotZ: currentTransform.rotZ).matrix3()

        var bestScore = -Float.greatestFiniteMagnitude
        var bestResult: AutoOrientResult?

        for cand in candidates {
            let (rx, ry) = eulerForDownNormal(ux: cand.0, uy: cand.1, uz: cand.2)
            let cx = Float(cos(Double(rx) * .pi / 180.0))
            let sxr = Float(sin(Double(rx) * .pi / 180.0))
            let cy = Float(cos(Double(ry) * .pi / 180.0))
            let syr = Float(sin(Double(ry) * .pi / 180.0))
            let rz0 = -syr
            let rz1 = cy * sxr
            let rz2 = cy * cx

            var minZ = Float.greatestFiniteMagnitude
            var maxZ = -Float.greatestFiniteMagnitude
            for i in 0..<nTris {
                let z0 = rz0 * triV0x[i] + rz1 * triV0y[i] + rz2 * triV0z[i]
                let z1 = rz0 * triV1x[i] + rz1 * triV1y[i] + rz2 * triV1z[i]
                let z2 = rz0 * triV2x[i] + rz1 * triV2y[i] + rz2 * triV2z[i]
                if z0 < minZ { minZ = z0 }
                if z1 < minZ { minZ = z1 }
                if z2 < minZ { minZ = z2 }
                if z0 > maxZ { maxZ = z0 }
                if z1 > maxZ { maxZ = z1 }
                if z2 > maxZ { maxZ = z2 }
            }

            let bedLimit = minZ + bedToleranceMm
            var contactArea: Float = 0
            var overhangArea: Float = 0
            for i in 0..<nTris {
                let nz = rz0 * triNx[i] + rz1 * triNy[i] + rz2 * triNz[i]
                if nz >= overhang45Cos { continue }
                let z0 = rz0 * triV0x[i] + rz1 * triV0y[i] + rz2 * triV0z[i]
                let z1 = rz0 * triV1x[i] + rz1 * triV1y[i] + rz2 * triV1z[i]
                let z2 = rz0 * triV2x[i] + rz1 * triV2y[i] + rz2 * triV2z[i]
                let triMaxZ = max(z0, max(z1, z2))
                if nz <= flatDownCos && triMaxZ <= bedLimit {
                    contactArea += triArea[i]
                } else {
                    overhangArea += triArea[i]
                }
            }

            let height = max(0, maxZ - minZ)
            let alignWithCurrent = rz0 * curMat[6] + rz1 * curMat[7] + rz2 * curMat[8]
            let score = contactArea * 3.0
                - overhangArea * 2.5
                - height * (totalArea * 0.0005)
                + alignWithCurrent * (totalArea * 0.001)

            if score > bestScore {
                bestScore = score
                bestResult = AutoOrientResult(
                    rotX: rx,
                    rotY: ry,
                    rotZ: currentTransform.rotZ,
                    contactAreaMm2: contactArea * Float(strideStep),
                    overhangAreaMm2: overhangArea * Float(strideStep)
                )
            }
        }
        return bestResult
    }
}
