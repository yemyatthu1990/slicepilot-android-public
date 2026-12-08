import CxxStdlib
import Foundation
import SliceCore

/// Swift handle on the native slicer — the iOS counterpart of
/// `android/app/src/main/java/world/yemyat/slicepilot/NativeLib.kt`.
///
/// Backed by `core/src/slice_engine.cpp` compiled into `libslice_core_ios.a` and linked into
/// `SliceCore` (Phase 2 of ios/PORTING.md).
public enum SliceEngine {
    /// Mirrors `NativeLib.isLoaded`: true once the linked native engine has loaded the profiles.
    public static var isLoaded: Bool { slicepilot.isLoaded() }

    private static func swiftString(_ cxx: std.string) -> String {
        let copy = cxx
        return String(cString: copy.__c_strUnsafe())
    }

    /// Engine version string, i.e. `nativeGetVersion()`.
    public static var version: String { swiftString(slicepilot.version()) }

    /// `nativeGetError()` — the failure text of the last operation.
    public static var lastError: String { swiftString(slicepilot.lastError()) }

    /// `nativeInit(dataDir, resDir)`: point the engine at the writable data dir and the
    /// directory holding the bundled `profiles/` tree.
    @discardableResult
    public static func initialize(dataDirectory: URL, resourcesDirectory: URL) -> Bool {
        dataDirectory.withUnsafeFileSystemRepresentation { data in
            resourcesDirectory.withUnsafeFileSystemRepresentation { res in
                guard let data, let res else { return false }
                return slicepilot.initialize(std.string(data), std.string(res))
            }
        }
    }

    /// Locate the bundled `profiles/` resource directory inside `Bundle.module` (or `Bundle.main`),
    /// create the app's writable `Application Support/SlicePilot` data directory, and initialize
    /// the native `PresetBundle`. Safe to call multiple times (no-ops once loaded).
    @discardableResult
    public static func initializeBundledEngine() -> Bool {
        if isLoaded { return true }
        guard let resDir = bundledResourcesDirectory() else { return false }
        let baseDir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let dataDir = baseDir.appendingPathComponent("SlicePilot", isDirectory: true)
        try? FileManager.default.createDirectory(at: dataDir, withIntermediateDirectories: true)
        return initialize(dataDirectory: dataDir, resourcesDirectory: resDir)
    }

    /// Returns the directory that contains the bundled `profiles/` subdirectory, if present.
    public static func bundledResourcesDirectory() -> URL? {
        let candidates: [URL?] = [
            Bundle.module.resourceURL,
            Bundle.main.resourceURL?.appendingPathComponent("SlicePilot_SliceKit.bundle", isDirectory: true),
            Bundle.main.resourceURL,
        ]
        let fm = FileManager.default
        for case let root? in candidates {
            let profiles = root.appendingPathComponent("profiles", isDirectory: true)
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: profiles.path, isDirectory: &isDir), isDir.boolValue {
                return root
            }
        }
        return nil
    }

    /// Path to the bundled demo cube (`demo/test_cube.stl`), if present.
    public static var bundledDemoCubeURL: URL? {
        guard let root = bundledResourcesDirectory() else { return nil }
        let url = root.appendingPathComponent("demo/test_cube.stl")
        return FileManager.default.fileExists(atPath: url.path) ? url : nil
    }

    // Preset catalogs, as the JSON string arrays Android parses via ui/NativeJson.kt.
    public static func printers() -> String { swiftString(slicepilot.printersJson()) }
    public static func filaments() -> String { swiftString(slicepilot.filamentsJson()) }
    public static func processes() -> String { swiftString(slicepilot.processesJson()) }
    public static func compatiblePrinters() -> String { swiftString(slicepilot.compatiblePrintersJson()) }
    public static func compatibleProcesses() -> String { swiftString(slicepilot.compatibleProcessesJson()) }
    public static func compatibleFilaments() -> String { swiftString(slicepilot.compatibleFilamentsJson()) }

    @discardableResult
    public static func selectPrinter(_ name: String) -> Bool {
        name.withCString { slicepilot.selectPrinter(std.string($0)) }
    }

    @discardableResult
    public static func selectProcess(_ name: String) -> Bool {
        name.withCString { slicepilot.selectProcess(std.string($0)) }
    }

    public static func inspectModel(at path: String) -> String {
        path.withCString { swiftString(slicepilot.inspectModel(std.string($0))) }
    }

    /// Parse a local STL or 3MF file via the native streaming preview parser (`preview_parse.cpp`).
    public static func parsePreview(path: String, targetTriangles: Int = 150_000) -> MeshData? {
        let result = path.withCString {
            slicepilot.parsePreview(std.string($0), Int32(targetTriangles))
        }
        guard result.ok, result.bbox.size() >= 6 else { return nil }
        let positions = Array(result.positions)
        let normals = Array(result.normals)
        let indices = result.indices.map { Int($0) }
        let partRows = Array(result.partRows)
        let partNames = result.partNames.map { swiftString($0) }
        let parts = MeshPart.fromRows(partRows, names: partNames)
        let triExt: [Int]? = result.triExt.empty() ? nil : result.triExt.map { Int($0) }
        return MeshData(
            positions: positions,
            normals: normals,
            indices: indices,
            minX: result.bbox[0],
            minY: result.bbox[1],
            minZ: result.bbox[2],
            maxX: result.bbox[3],
            maxY: result.bbox[4],
            maxZ: result.bbox[5],
            parts: parts,
            triExtruders: triExt
        )
    }

    private final class ProgressCallbackBox: @unchecked Sendable {
        let handler: @Sendable (Int, String, Int) -> Void
        init(_ handler: @escaping @Sendable (Int, String, Int) -> Void) {
            self.handler = handler
        }
    }

    private static let progressLock = NSLock()
    private nonisolated(unsafe) static var activeProgressBox: ProgressCallbackBox?

    private static let cProgressTrampoline: slicepilot.SliceProgressFn = { step, textPtr, percent, ctx in
        guard let ctx else { return }
        let box = Unmanaged<ProgressCallbackBox>.fromOpaque(ctx).takeUnretainedValue()
        let text = textPtr.map { String(cString: $0) } ?? ""
        box.handler(Int(step), text, Int(percent))
    }

    public static func sliceWithOverrides(
        modelPath: String,
        printerName: String,
        filamentName: String,
        processName: String,
        overridesIni: String = "",
        supportFilamentName: String = "",
        outPath: String,
        onProgress: (@Sendable (Int, String, Int) -> Void)? = nil
    ) -> Bool {
        var ctxPtr: UnsafeMutableRawPointer? = nil
        var fn: slicepilot.SliceProgressFn? = nil
        if let onProgress {
            let box = ProgressCallbackBox(onProgress)
            progressLock.lock()
            activeProgressBox = box
            progressLock.unlock()
            ctxPtr = Unmanaged.passUnretained(box).toOpaque()
            fn = cProgressTrampoline
        } else {
            progressLock.lock()
            activeProgressBox = nil
            progressLock.unlock()
        }
        return modelPath.withCString { mp in
            printerName.withCString { pn in
                filamentName.withCString { fnStr in
                    processName.withCString { pr in
                        overridesIni.withCString { ov in
                            supportFilamentName.withCString { sf in
                                outPath.withCString { op in
                                    slicepilot.sliceWithOverrides(
                                        std.string(mp),
                                        std.string(pn),
                                        std.string(fnStr),
                                        std.string(pr),
                                        std.string(ov),
                                        std.string(sf),
                                        std.string(op),
                                        fn,
                                        ctxPtr
                                    )
                                }
                            }
                        }
                    }
                }
            }
        }
    }

    public static func setModelTransform(_ t: ModelTransform) {
        slicepilot.setModelTransformWithScale(
            t.rotX, t.rotY, t.rotZ,
            t.mirrorX, t.mirrorY, t.mirrorZ,
            t.offsetX, t.offsetY,
            t.scaleX, t.scaleY, t.scaleZ
        )
    }

    public static func setPartPoses(_ rows: [Float], rowCount: Int) {
        if rows.isEmpty || rowCount <= 0 {
            slicepilot.setPartPosesWithScale(nil, 0)
            return
        }
        rows.withUnsafeBufferPointer { buf in
            slicepilot.setPartPosesWithScale(buf.baseAddress, Int32(rowCount))
        }
    }

    public static var isRunning: Bool { slicepilot.isRunning() }

    public static func cancel() { slicepilot.cancel() }
}
