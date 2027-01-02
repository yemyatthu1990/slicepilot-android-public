//
//  PrintSetupViewModel.swift
//
//  The slice of `android/app/src/main/java/world/yemyat/slicepilot/ui/AppViewModel.kt` that
//  `ui/PrintSetupScreen.kt` and `ui/AdvancedSettings.kt` read and call: the five preset rows,
//  the Advanced-sheet overrides, the multi-colour/AMS state, the part poses, and the derived
//  answers the screen renders (`fits`, the plate colour, the process preset, the material list).
//
//  Android ships one 5,038-line view model and every screen subscribes to all of it; this target gives
//  each screen its own (`HomeViewModel`, `LibraryViewModel(home:)`, `PrinterViewModel`), so the port of
//  a screen is the port of *its slice*. The value types that slice returns - `SliceConfig`,
//  `MaterialOption`, `ModelTransform`, `MeshData`/`PartPlacement`, `MultiColourMapping`, `PrintSlot` -
//  live in `SliceKit/Models` (their Kotlin homes are `AppViewModel.kt`, `preview/ModelTransform.kt`,
//  `model/MeshData.kt` + `model/MeshPart.kt`, `ui/MultiColourMapping.kt`, `cloud/MqttManager.kt`);
//  this file is the observable seam over them.
//
//  Two things Kotlin does that this file cannot, both stated rather than faked:
//
//  * **prefs.** Kotlin reads `setup_quality` / `setup_process` / `setup_plate` / `nozzle_size` from
//    `SharedPreferences` and writes them back from each setter. No Swift type has a prefs layer yet
//    (nothing in this target persists anything), so the values are in-memory and each setter keeps the
//    Kotlin write where it belongs, ready for the day the layer exists. The alternative - inventing a
//    `UserDefaults` wrapper here - would give one screen a persistence mechanism the other four don't
//    have, which is how the two platforms end up disagreeing about what survives a restart.
//  * **analytics.** Every setter ends with `EventNotifier.trackEvent(...)`. `EventNotifier` (and its
//    Crashlytics backend) is Android-only and unported; the calls are kept as comments on the members
//    where they change behaviour (a profile selection, a slot mapping) so a future port finds them, and
//    omitted where they are pure telemetry.
//

import Combine
import Foundation
import SliceKit

/// A printer's build volume in millimetres. Kotlin spells this `Triple<Float, Float, Float>`, which
/// forces every caller to remember which slot is which; the fields are named because two callers use
/// the depth (the fit check and the "120×120×200 mm" line) and one of them had a bug about it.
public struct PrintVolume: Hashable, Sendable {
    public let width: Float
    public let depth: Float
    public let height: Float
    /// Where the plate starts in the G-code: 0,0 can be its middle, and the nozzle can sit beside the point the printer moves.
    public let originX: Float
    public let originY: Float

    public init(width: Float, depth: Float, height: Float, originX: Float = 0, originY: Float = 0) {
        self.width = width
        self.depth = depth
        self.height = height
        self.originX = originX
        self.originY = originY
    }
}

/// The print-setup state `PrintSetupView` and `AdvancedSettingsSheet` render.
@MainActor
final class PrintSetupViewModel: ObservableObject {
    /// Shared app state owned by `RootView`: model path/loading/errors live on `HomeViewModel`,
    /// printer selection & filament reports live on `home.printer`, so Home, Printer and Print setup
    /// never disagree about the active model or machine.
    let home: HomeViewModel
    var printerVM: PrinterViewModel { home.printer }
    let customPresetStore = CustomSlicePresetStore()

    private var cancellables: Set<AnyCancellable> = []

    // MARK: - Native presets (AppViewModel.kt:2111-2160, :3025)

    /// `NativeLib.nativeGetPrinters()` - every machine profile the engine knows.
    @Published private(set) var printerProfiles: [String]
    /// The OrcaSlicer profiles the user added.
    @Published private(set) var importedProfiles: [ImportedProfiles.Item]
    @Published private(set) var importingProfiles = false
    @Published var profileImportResult: ImportedProfiles.ImportResult?

    private let orcaCloud = OrcaCloud()
    /// The signed-in account's name ("" when it has none), or nil when signed out.
    @Published private(set) var orcaCloudAccount: String?
    @Published private(set) var orcaCloudBusy = false
    @Published private(set) var orcaCloudError: String?
    /// Set while Orca's login page is open.
    @Published var orcaCloudAttempt: OrcaCloud.Attempt?
    /// `setupProcessOptions()` - `NativeLib.nativeGetCompatibleProcesses()`.
    @Published private(set) var processProfiles: [String]
    /// `NativeLib.nativeGetCompatibleFilaments()` for the selected printer.
    @Published private(set) var filamentProfiles: [String]

    // MARK: - The rows the screen drives (AppViewModel.kt:2841-2852)

    /// `setupMaterial` - Kotlin stores the *key* string; this stores the whole option because the
    /// Material row and `startSlice` both need its profile, colour and tray, and re-deriving them from
    /// a key means keeping the option list in step with the stored value.
    @Published private(set) var setupMaterial: MaterialOption?
    /// `setupQuality` - the Draft/Standard/Quality tier (Kotlin default `"Standard"`).
    @Published private(set) var setupQuality: String
    /// `setupProcess` - the explicit preset pick; `nil` means "derive it from the tier" (Kotlin default `null`).
    @Published private(set) var setupProcess: String?
    /// `setupPlate` - Smooth or Textured (Kotlin default `"Textured"`).
    @Published private(set) var setupPlate: String

    /// `selectedNozzle` - the nozzle the chosen printer profile carries (Kotlin default `"0.4"`).
    @Published private(set) var selectedNozzle: String {
        didSet {
            // A layer height picked for a wider nozzle goes when this one can't print it.
            guard let nozzle = Float(selectedNozzle) else { return }
            if [config, ownConfig].contains(where: { $0.layerHeight.map { !LayerHeights.fits($0, nozzle: nozzle) } ?? false }) {
                mutate { $0.layerHeight = $0.layerHeight.flatMap { LayerHeights.fits($0, nozzle: nozzle) ? $0 : nil } }
            }
        }
    }

    // MARK: - Multi-colour / AMS (AppViewModel.kt:2855-2870)

    /// `modelFilamentInfo` - what the loaded file declares, parsed from the engine's inspect JSON.
    @Published private(set) var modelFilamentInfo: ModelFilamentInfo?
    /// `multiColourEnabled` - the "Print with AMS" switch (Kotlin default `true`).
    @Published private(set) var multiColourEnabled: Bool = true
    /// `amsSlotOverrides` - the user's spool choices; empty means "auto-match them".
    @Published private(set) var amsSlotOverrides: [Int: FilamentSlot] = [:]
    /// `spoolProfileOverrides` - Filament profiles picked for printer-reported spools, keyed by
    /// `spoolProfileKey`. Kept across launches: someone printing Rapid PETG from slot 2 should not
    /// re-pick it on every print.
    @Published private(set) var spoolProfileOverrides: [String: String] =
        UserDefaults.standard.dictionary(forKey: Prefs.spoolProfiles) as? [String: String] ?? [:]

    // MARK: - The config the rows produce (AppViewModel.kt:2841, :1181-1441)

    /// `config` - the whole `SliceConfig`. Kotlin keeps it in one `MutableStateFlow` and every override
    /// setter writes through `updateConfig`, so the Advanced sheet and the Print button can never disagree.
    @Published private(set) var config = SliceConfig()
    /// `config` without what the open project asks for: the user's own settings, which the next model starts from.
    private var ownConfig = SliceConfig()

    // MARK: - The model and its poses (AppViewModel.kt:366-470)

    /// `mesh` - the parsed model. Kotlin sets it in `loadModel`; the iOS mesh arrives with Phase 2's
    /// `SliceEngine` mesh API (`SliceEngine.parsePreview` has no Swift entry point yet), so it is nil
    /// today and the screen renders the same "no model yet" states Android renders before a file is chosen.
    @Published var mesh: MeshData?
    /// `partPoses` - one pose per part, or nil on a mesh too old to have a part table.
    @Published var partPoses: [ModelTransform]?
    /// True once the user moved a piece themselves. An auto-arranged layout (load, Arrange, plate
    /// switch) is ours to slide aside for the prime tower; a hand-placed one is not.
    private var partsUserPlaced = false

    /// Whether the slicer may slide the whole model to make room for the prime tower: only when
    /// nobody placed it by hand - an auto-arranged piece layout, or one centred model.
    var allowModelShift: Bool {
        if let poses = partPoses, !poses.isEmpty { return !partsUserPlaced }
        return abs(modelTransform.offsetX) < 1e-3 && abs(modelTransform.offsetY) < 1e-3
    }
    /// `selectedPart` - the part the full-screen pose sheet edits.
    @Published var selectedPart: Int = 0
    /// `partsSkipped` - parts the model contains but this print leaves off.
    @Published var partsSkipped: Set<Int> = []
    /// `modelTransform` - the whole-model pose for files with no per-part layout.
    @Published var modelTransform = ModelTransform()

    /// Plates defined in a multi-plate `.3mf` (`Metadata/model_settings.config`).
    @Published private(set) var modelPlates: [ThreeMFPlate] = []
    /// Active 0-based index into `modelPlates`, or `nil` when showing all parts across plates.
    @Published private(set) var selectedPlateIndex: Int? = nil
    /// Next unprinted plate of a multi-plate `.3mf`, surfaced on the Print Monitor / Finished screen.
    @Published private(set) var nextPlateAfterPrint: NextPlateAction? = NextPlateStore.restore()
    /// Plate index requested when reopening a multi-plate `.3mf` via `openNextPlateAfterPrint()`.
    private var pendingInitialPlateIndex: Int? = nil

    // MARK: - Several models on one plate (AppViewModel.kt "Several models on one plate")

    /// The files on the plate, in the order they joined. The first one is `modelPath`, and its print
    /// settings are the ones in force.
    @Published private(set) var plateFiles: [PlateFile] = []
    /// True while the user is out looking for another model for the plate: the next one picked, from
    /// wherever, joins what is on it.
    @Published var addingToPlate = false
    /// The name of the model that is being read right now, to join the plate.
    @Published private(set) var addingModel: String?
    /// Models joining or leaving the plate. They take turns, each working on what the one before left.
    private var plateTasks: [Task<Void, Never>] = []
    /// Files on their way to the plate, which nothing may overwrite either (see `keepForPlate`).
    private var joiningPaths: [String] = []
    /// The build plates and print settings of the first file being read.
    @Published private var readTask: Task<Void, Never>?
    /// Files picked in one go that are not on the plate yet, the one that goes first in front.
    private var pickedTogether: [URL] = []
    /// Opening the first of `pickedTogether`; the others follow once it is on the plate.
    private var openingTask: Task<Void, Never>?
    /// How the models did that are joining the plate now.
    private var plateReport = PlateReport()
    /// Models that came in while `sliceOnScreen`.
    private var waitingModels: [URL] = []
    /// True while a slice of the plate is on screen; false closes it. A model that comes in meanwhile waits:
    /// the G-code, and the spools it prints from, belong to the plate as it was sliced.
    @Published var sliceOnScreen = false {
        didSet {
            guard !sliceOnScreen else { return }
            let waiting = waitingModels
            waitingModels = []
            for file in waiting { readAddedModel(file) }
        }
    }

    // MARK: - 3D text stamps (AppViewModel.kt:365-384)

    /// Active text engraving/embossing stamps anchored to the loaded model.
    @Published private(set) var textStamps: [TextStamp] = []
    /// Wrapped preview mesh (text-local mm) per stamp id.
    @Published private(set) var textMeshes: [Int64: MeshData] = [:]
    /// Bumped per stamp whenever its mesh is rebuilt, so the viewport re-uploads only what changed.
    @Published private(set) var textMeshRevisions: [Int64: Int] = [:]
    private var textMeshRevisionCounter = 0
    @Published private(set) var selectedTextStampId: Int64?
    /// How each stamp fits the surface under it (from the wrapped preview build).
    @Published private(set) var textFits: [Int64: TextFit] = [:]
    /// Bumped whenever `mesh` is replaced, so the native text surface is re-sent exactly once per model.
    private var meshGeneration = 0
    private var nextTextStampId: Int64 = 1
    private var textMeshTasks: [Int64: Task<Void, Never>] = [:]
    private let textPreviewBuilder = TextPreviewBuilder()

    // MARK: - Forwarded Home/Printer state

    var modelPath: String? { home.modelPath }
    var modelFileName: String? {
        home.modelPath.map { URL(fileURLWithPath: $0).lastPathComponent }
    }
    var modelLoading: Bool { home.modelLoading || readTask != nil }
    var modelLoadProgress: Int? { home.modelLoadProgress }
    var modelError: ModelError? { home.modelError }
    var selectedPrinter: ConnectedPrinter? { printerVM.selectedPrinter }

    // MARK: - Persistence keys (`UserDefaults`)

    private enum Prefs {
        static let quality = "slicepilot.setup_quality"
        static let process = "slicepilot.setup_process"
        static let plate = "slicepilot.setup_plate"
        static let nozzle = "slicepilot.nozzle_size"
        static let printer = "slicepilot.setup_printer"
        static let multiColour = "slicepilot.multi_colour"
        static let supportEnabled = "slicepilot.support_enabled"
        static let supportStyle = "slicepilot.support_style"
        static let supportOnPlateOnly = "slicepilot.support_plate_only"
        static let towerWallInModelMaterial = "slicepilot.tower_wall_model_material"
        static let adhesion = "slicepilot.adhesion"
        static let seamPosition = "slicepilot.seam_position"
        static let ironing = "slicepilot.ironing"
        static let nozzleTemp = "slicepilot.nozzle_temp"
        static let bedTemp = "slicepilot.bed_temp"
        static let flushMultiplier = "slicepilot.flush_multiplier"
        static let flushPairs = "slicepilot.flush_pairs"
        static let spoolProfiles = "slicepilot.spool_profile_overrides"
    }

    // MARK: - Initial state

    init(home: HomeViewModel) {
        self.home = home
        let defaults = UserDefaults.standard
        let allPrinters = Self.stringArray(fromJSON: SliceEngine.printers())
        printerProfiles = allPrinters
        let imported = SliceEngine.importedPresets()
        Self.importedMachines = Self.parseMachines(ImportedProfiles.machines(fromJSON: imported))
        importedProfiles = ImportedProfiles.items(fromJSON: imported)
        setupQuality = defaults.string(forKey: Prefs.quality) ?? "Standard"
        setupProcess = defaults.string(forKey: Prefs.process)
        setupPlate = Self.ownPlate
        selectedNozzle = defaults.string(forKey: Prefs.nozzle) ?? "0.4"
        if defaults.object(forKey: Prefs.multiColour) != nil {
            multiColourEnabled = defaults.bool(forKey: Prefs.multiColour)
        }

        // Pick persisted or default Centauri Carbon 2 / Centauri Carbon 0.4 mm profile and select it natively.
        let savedPrinter = defaults.string(forKey: Prefs.printer)
        let preferredPrinter: String? = {
            if let savedPrinter, allPrinters.contains(savedPrinter) { return savedPrinter }
            return allPrinters.first(where: {
                $0.localizedCaseInsensitiveContains("Centauri Carbon 2") && $0.contains("0.4") && !$0.contains("+")
            }) ?? allPrinters.first(where: {
                $0.localizedCaseInsensitiveContains("Centauri Carbon") && $0.contains("0.4") && !$0.contains("C")
            }) ?? allPrinters.first
        }()
        if SliceEngine.isLoaded, let preferredPrinter {
            _ = SliceEngine.selectPrinter(preferredPrinter)
            home.slicerProfile = preferredPrinter
        }
        let compatProcs = Self.stringArray(fromJSON: SliceEngine.compatibleProcesses())
        processProfiles = compatProcs.isEmpty ? Self.stringArray(fromJSON: SliceEngine.processes()) : compatProcs
        let compatFils = Self.stringArray(fromJSON: SliceEngine.compatibleFilaments())
        filamentProfiles = compatFils.isEmpty ? Self.stringArray(fromJSON: SliceEngine.filaments()) : compatFils

        var initial = SliceConfig()
        if SliceEngine.isLoaded {
            initial.printer = preferredPrinter
        }
        if defaults.object(forKey: Prefs.supportEnabled) != nil {
            initial.supportEnabled = defaults.bool(forKey: Prefs.supportEnabled)
        }
        if let style = defaults.string(forKey: Prefs.supportStyle) {
            initial.supportStyle = style
        }
        if defaults.object(forKey: Prefs.supportOnPlateOnly) != nil {
            initial.supportOnPlateOnly = defaults.bool(forKey: Prefs.supportOnPlateOnly)
        }
        initial.towerWallInModelMaterial = defaults.bool(forKey: Prefs.towerWallInModelMaterial)
        if let adhesion = defaults.string(forKey: Prefs.adhesion) {
            initial.adhesion = adhesion
        }
        if let seam = defaults.string(forKey: Prefs.seamPosition) {
            initial.seamPosition = seam
        }
        if defaults.object(forKey: Prefs.ironing) != nil {
            initial.ironing = defaults.bool(forKey: Prefs.ironing)
        }
        if defaults.object(forKey: Prefs.nozzleTemp) != nil {
            initial.nozzleTemp = defaults.integer(forKey: Prefs.nozzleTemp)
        }
        if defaults.object(forKey: Prefs.bedTemp) != nil {
            initial.bedTemp = defaults.integer(forKey: Prefs.bedTemp)
        }
        if defaults.object(forKey: Prefs.flushMultiplier) != nil {
            initial.flushMultiplier = defaults.float(forKey: Prefs.flushMultiplier)
        }
        initial.flushPairs = decodeFlushPairs(defaults.string(forKey: Prefs.flushPairs))
        config = initial
        ownConfig = initial
        Task { orcaCloudAccount = await orcaCloud.session?.name }

        // Keep PrintSetupView reactive to changes on the shared Home and Printer view models
        // without duplicating any of their state.
        home.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        home.$parsedMesh
            .sink { [weak self] nextMesh in
                guard let self else { return }
                self.stopAddingModels()
                self.clearTextStamps()
                self.meshGeneration += 1
                self.mesh = nextMesh
                self.plateFiles = nextMesh.map { [PlateFile(path: self.home.modelPath ?? "", mesh: $0)] } ?? []
                self.modelTransform = ModelTransform()
                self.amsSlotOverrides = [:]
                self.partsSkipped = []
                self.selectedPart = 0
                self.modelPlates = []
                self.selectedPlateIndex = nil
                self.applyProjectPrintSettings(nil)
                let vol = self.plateVolume
                self.partsUserPlaced = false
                if let nextMesh, nextMesh.partsForRendering.count > 1 {
                    self.partPoses = PartPlacement.defaultPoses(nextMesh, plateW: vol.width, plateH: vol.depth)
                } else {
                    self.partPoses = nil
                }

                guard let nextMesh, let path = self.home.modelPath else { return }
                let fileURL = URL(fileURLWithPath: path)
                guard fileURL.pathExtension.lowercased() == "3mf" else {
                    self.pendingInitialPlateIndex = nil
                    return
                }
                let expectedParts = nextMesh.parts.count
                self.readTask = Task { [weak self] in
                    let (plates, projSettings) = await Task.detached(priority: .userInitiated) {
                        (
                            expectedParts > 1 ? ThreeMFPlateReader.read(url: fileURL, expectedPartCount: expectedParts) : [],
                            ProjectSettingsReader.read(url: fileURL)
                        )
                    }.value
                    guard let self, !Task.isCancelled else { return }
                    self.modelPlates = plates
                    self.plateFiles[0].plates = plates
                    if plates.count > 1 {
                        let initialIdx = self.pendingInitialPlateIndex.flatMap { plates.indices.contains($0) ? $0 : nil } ?? 0
                        self.pendingInitialPlateIndex = nil
                        self.selectModelPlate(initialIdx, plateW: vol.width, plateH: vol.depth)
                    } else {
                        self.pendingInitialPlateIndex = nil
                        self.selectedPlateIndex = nil
                    }
                    self.applyProjectPrintSettings(projSettings)
                    self.readTask = nil
                }
            }
            .store(in: &cancellables)
        home.$inspectedFilamentJson
            .sink { [weak self] json in
                guard let self else { return }
                self.updateModelFilamentInfo(json: json, triExtruders: self.home.parsedMesh?.triExtruders)
                if !self.plateFiles.isEmpty { self.plateFiles[0].filaments = self.modelFilamentInfo }
            }
            .store(in: &cancellables)
        home.printer.$selectedPrinter
            .sink { [weak self] nextPrinter in
                guard let self, let nextPrinter else { return }
                self.syncPrinterProfile(for: nextPrinter, preferNozzle: false)
            }
            .store(in: &cancellables)
        home.printer.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        customPresetStore.objectWillChange
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        Self.emptyPlateFolder(keeping: nextPlateAfterPrint?.modelPath)
    }

    // MARK: - The five rows

    /// The materials the Material row offers. `printSetupMaterials()` (AppViewModel.kt:2878): the
    /// printer's real trays first, then a single loaded spool, then the engine's whole compatible list.
    var printSetupMaterials: [MaterialOption] {
        let compatible = filamentProfiles
        guard let selected = printerVM.selectedPrinter,
              let filament = printerVM.filament(for: selected)
        else {
            return allMaterials
        }
        let realTrays = filament.trays
        if !realTrays.isEmpty {
            let opts = realTrays
                .sorted { ($0.canvasId, $0.trayId) < ($1.canvasId, $1.trayId) }
                .compactMap { tray -> MaterialOption? in
                    let type = tray.type.isEmpty ? tray.name : tray.type
                    guard let profile = spoolProfile(compatible, trayId: tray.trayId, canvasId: tray.canvasId, name: tray.name, type: type)
                    else { return nil }
                    return MaterialOption(
                        label: type.isEmpty ? Self.friendly(profile) : type,
                        profile: profile,
                        colorHex: tray.colorHex,
                        trayId: tray.trayId,
                        canvasId: tray.canvasId,
                        spoolType: type
                    )
                }
                .reduce(into: [MaterialOption]()) { acc, option in
                    if !acc.contains(where: { $0.key == option.key }) { acc.append(option) }
                }
            if !opts.isEmpty { return opts }
        }
        if filament.present, !filament.name.isEmpty || filament.colorHex != nil {
            let name = filament.name.isEmpty ? "Filament" : filament.name
            if let profile = spoolProfile(compatible, trayId: nil, canvasId: nil, name: name, type: name) {
                return [MaterialOption(label: name, profile: profile, colorHex: filament.colorHex, spoolType: name)]
            }
        }
        return allMaterials
    }

    /// Every filament of the printer with the one to start with in front (many printers don't say what is
    /// loaded), then the user's own (`BundledProfileCatalog.withDefaultFirst`).
    private var allMaterials: [MaterialOption] {
        let imported = Set(importedProfiles.filter { $0.kind == .filament }.map(\.name))
        var names = filamentProfiles.filter(imported.contains) + filamentProfiles.filter { !imported.contains($0) }
        let makerDefault = config.printer.flatMap { Self.machineMetadata(for: $0)?.defaultFilament }
        if let first = names.firstIndex(where: { $0 == makerDefault })
            ?? names.firstIndex(where: { $0.hasPrefix("Generic PLA @") }) {
            names.insert(names.remove(at: first), at: 0)
        }
        return names.map { MaterialOption(label: Self.friendly($0), profile: $0, colorHex: nil) }
    }

    /// `spoolProfileKey` (AppViewModel.kt) - printer profile, canvas, tray and the spool's type.
    private func spoolProfileKey(trayId: Int?, canvasId: Int?, type: String) -> String {
        Self.spoolProfileKey(printer: config.printer ?? "", trayId: trayId, canvasId: canvasId, type: type)
    }

    private nonisolated static func spoolProfileKey(printer: String, trayId: Int?, canvasId: Int?, type: String) -> String {
        [printer, String(canvasId ?? -1), String(trayId ?? -1),
         type.trimmingCharacters(in: .whitespaces).uppercased()].joined(separator: "|")
    }

    /// The user's pick for this spool when it still applies, else the best match for what it reports.
    private func spoolProfile(_ compatible: [String], trayId: Int?, canvasId: Int?, name: String, type: String) -> String? {
        if let picked = spoolProfileOverrides[spoolProfileKey(trayId: trayId, canvasId: canvasId, type: type)],
           compatible.contains(picked) {
            return picked
        }
        return MultiColourMapping.matchTrayPreset(compatible, name: name, type: type)
    }

    /// `setupFilamentProfileOptions(spoolType)` - what a Filament profile row offers: the family first.
    func setupFilamentProfileOptions(spoolType: String) -> [String] {
        MultiColourMapping.presetsForType(filamentProfiles, type: spoolType)
    }

    /// `setSpoolProfile(...)` - remember `profile` for the spool in (canvas, tray) holding `spoolType`;
    /// nil ids are the single reported spool. The Material row keeps its selection (the key names the
    /// spool), but the stored option carries the old preset, so it is swapped for the fresh one.
    func setSpoolProfile(trayId: Int?, canvasId: Int?, spoolType: String, profile: String) {
        spoolProfileOverrides[spoolProfileKey(trayId: trayId, canvasId: canvasId, type: spoolType)] = profile
        UserDefaults.standard.set(spoolProfileOverrides, forKey: Prefs.spoolProfiles)
        if let current = setupMaterial, let fresh = printSetupMaterials.first(where: { $0.key == current.key }) {
            setSetupMaterial(fresh)
        }
    }

    /// `setupProcessOptions()` - every preset the selected printer offers; the Process row's list.
    var setupProcessOptions: [String] { processProfiles }

    /// `printSetupProcess(tier:procs:)` (AppViewModel.kt) - the preset a slice uses for a tier:
    /// the explicit Process pick when it still exists, otherwise the one `QualityTiers` finds for the
    /// tier. One answer serves the row, the Advanced sheet header, the slice and the print, so a label
    /// cannot disagree with what gets sliced.
    func printSetupProcess(tier: String? = nil, procs: [String]? = nil) -> String? {
        let tier = tier ?? setupQuality
        let procs = procs ?? setupProcessOptions
        if let picked = setupProcess, procs.contains(picked) { return picked }
        let printer = config.printer ?? ""
        return QualityTiers.pick(
            tier: tier,
            presets: procs,
            makerDefault: Self.defaultProcess(for: printer),
            nozzle: Float(selectedNozzle) ?? 0.4
        )
    }

    /// `bedTypeForPlate(plate)` - the slicer's bed name for a plate surface.
    func bedType(for plate: String) -> String {
        plate == "Smooth" ? "High Temp Plate" : "Textured PEI Plate"
    }

    /// `plateColorHex(plate)` - the swatch the plate row and the preview both paint with.
    func plateColorHex(for plate: String) -> String {
        plate == "Smooth" ? "#8C93A0" : "#2A2E36"
    }

    /// What the printer and nozzle rows depend on. A LAN printer reports several times a second and
    /// the screens are drawn anew each time, so the bundled printers are only gone through again
    /// when one of these changes (Android: `remember(printer, config.printer)`).
    private struct PrinterRowInputs: Equatable {
        let model: String
        let name: String
        let isKlipper: Bool
        let profile: String?
    }

    private var printerOptionsMemo: (inputs: PrinterRowInputs, options: [String])?
    private var nozzleSizesMemo: (inputs: PrinterRowInputs, sizes: [String])?

    private func printerRowInputs(_ printer: ConnectedPrinter) -> PrinterRowInputs {
        PrinterRowInputs(
            model: printer.model,
            name: printer.name,
            isKlipper: printer.localProtocol == .moonraker,
            profile: config.printer
        )
    }

    /// Machine profiles the Printer row offers: strict matches for the connected printer, or all
    /// bundled profiles (prioritizing current / Klipper profiles) when unmatched or generic.
    func setupPrinterOptions() -> [String] {
        let all = printerProfiles
        guard let printer = printerVM.selectedPrinter else { return all.sorted() }
        let inputs = printerRowInputs(printer)
        if let memo = printerOptionsMemo, memo.inputs == inputs { return memo.options }
        let options = PrinterProfileMatcher.setupPrinterOptions(
            model: inputs.model,
            catalog: all,
            name: inputs.name,
            currentProfile: inputs.profile,
            dualizedCurrent: inputs.profile.flatMap { Self.dualizeProfile($0, model: inputs.model) },
            isKlipperProtocol: inputs.isKlipper
        )
        printerOptionsMemo = (inputs, options)
        return options
    }

    var allPrinterProfiles: [String] {
        printerProfiles.sorted()
    }

    func nozzleSizesForSelectedPrinter() -> [String] {
        guard let printer = printerVM.selectedPrinter else { return ["0.4"] }
        let inputs = printerRowInputs(printer)
        if let memo = nozzleSizesMemo, memo.inputs == inputs { return memo.sizes }
        let sizes = PrinterProfileMatcher.nozzleSizesFor(
            model: inputs.model,
            catalog: printerProfiles,
            name: inputs.name,
            currentProfile: inputs.profile,
            isKlipperProtocol: inputs.isKlipper
        )
        nozzleSizesMemo = (inputs, sizes)
        return sizes
    }

    private func printerProfilePrefKey(for printer: ConnectedPrinter) -> String {
        "slicepilot.printer_profile.\(printer.id)"
    }

    private func syncPrinterProfile(for printer: ConnectedPrinter, preferNozzle: Bool) {
        guard !printerProfiles.isEmpty else { return }
        let prefKey = printerProfilePrefKey(for: printer)
        let saved = UserDefaults.standard.string(forKey: prefKey)
            .flatMap { printerProfiles.contains($0) ? $0 : nil }
        let resolved: String?
        if let saved,
           !preferNozzle || Self.importedMachines[Self.normalizeProfileName(saved)]?.nozzle == selectedNozzle {
            resolved = saved
        } else {
            resolved = PrinterProfileMatcher.findProfile(
                model: printer.model,
                nozzle: selectedNozzle,
                catalog: printerProfiles,
                name: printer.name,
                currentProfile: saved ?? config.printer,
                isKlipperProtocol: printer.localProtocol == .moonraker,
                isOctoPrintProtocol: printer.lanProtocol == .octoprint
            )
        }
        guard let target = resolved else { return }
        if preferNozzle, saved != nil {
            UserDefaults.standard.set(target, forKey: prefKey)
        }
        if config.printer != target {
            setSetupPrinter(target, persistForPrinter: false)
        }
    }

    /// `lanSpools()` (AppViewModel.kt:2442) - spools the connected local printer reported (sorted).
    func lanSpools() -> [LoadedTray] {
        guard let p = printerVM.selectedPrinter,
              let filament = printerVM.filament(for: p)
        else { return [] }
        return filament.trays.sorted { ($0.canvasId, $0.trayId) < ($1.canvasId, $1.trayId) }
    }

    /// `setPrintSlot(canvasId, trayId)` (AppViewModel.kt:2452) - manual slot pick when a local
    /// printer reported no spools.
    func setPrintSlot(canvasId: Int, trayId: Int) {
        mutate {
            $0.filamentCanvasId = canvasId
            $0.filamentTrayId = trayId
        }
    }

    /// `requestAccessCodeEntry()` (AppViewModel.kt:2570) - routes to the connect sheet so the user
    /// can supply the printer's access code.
    func requestAccessCodeEntry() {
        home.openConnect()
    }

    // MARK: - Row setters (AppViewModel.kt:3039-3060)

    /// `setSetupMaterial(key)` + `setFilamentFor(...)` collapsed: choosing a material row sets the
    /// filament preset, its colour and its spool on the config in one step, which is what the Android
    /// sheet ends up doing across its two calls.
    func setSetupMaterial(_ option: MaterialOption?) {
        setupMaterial = option
        mutate {
            $0.filament = option?.profile
            $0.filamentColor = option?.colorHex
            $0.filamentTrayId = option?.trayId
            $0.filamentCanvasId = option?.canvasId
        }
    }

    /// `setSetupQuality(tier)` - and hands the preset choice back to the tier, because the tier is what
    /// names the preset.
    func setSetupQuality(_ tier: String) {
        setupQuality = tier
        UserDefaults.standard.set(tier, forKey: Prefs.quality)
        setSetupProcess(nil)
    }

    /// `setSetupProcess(_:)` - the Process row's pick; `nil` means "derive it from the Quality tier".
    func setSetupProcess(_ process: String?) {
        guard setupProcess != process else { return }
        setupProcess = process
        if let process {
            UserDefaults.standard.set(process, forKey: Prefs.process)
        } else {
            UserDefaults.standard.removeObject(forKey: Prefs.process)
        }
    }

    /// `setSetupPlate(plate)`
    func setSetupPlate(_ plate: String) {
        setupPlate = plate
        UserDefaults.standard.set(plate, forKey: Prefs.plate)
    }

    /// The plate the user chose. The open project can ask for another one.
    private static var ownPlate: String { UserDefaults.standard.string(forKey: Prefs.plate) ?? "Textured" }

    /// `setSetupPrinter(profile)` - select natively, remember per connected printer, sync nozzle
    /// diameter, and refresh compatible processes/filaments for the new machine.
    /// Adds the presets in `urls`: `.json` files and the bundles OrcaSlicer exports (`importProfiles` in AppViewModel.kt).
    func importProfiles(from urls: [URL]) {
        guard !urls.isEmpty, SliceEngine.isLoaded, !importingProfiles else { return }
        importingProfiles = true
        Task {
            let result = await Task.detached(priority: .userInitiated) { Self.importFiles(urls) }.value
            importingProfiles = false
            showImported(result, source: "file")
        }
    }

    private func showImported(_ imported: ImportedProfiles.ImportResult, source: String) {
        var result = imported
        let before = Set(importedProfiles)
        refreshImportedProfiles()
        // One printer: that is what they want to slice for. A bundle with every nozzle size is their pick,
        // and an update from Orca Cloud brings the printers they already had.
        let printers = result.imported.filter { $0.kind == .printer }
        if printers.count == 1, source == "file" || !before.contains(printers[0]) {
            setSetupPrinter(printers[0].name)
        } else if let current = config.printer, !result.imported.isEmpty {
            // The same name again brings new settings, and the lists of the current printer can have grown.
            setSetupPrinter(current, persistForPrinter: false)
        }
        result.imported.sort { $0.id < $1.id }
        profileImportResult = result
    }

    // MARK: - Profiles from Orca Cloud

    func orcaCloudOpenSignIn() {
        orcaCloudError = nil
        orcaCloudAttempt = OrcaCloud.Attempt()
    }

    func orcaCloudFailed(_ message: String) {
        orcaCloudAttempt = nil
        orcaCloudError = message
    }

    /// `signIn` leaves the session in the client it is given.
    func orcaCloudSignIn(method: String, signIn: @escaping @Sendable (OrcaCloud) async throws -> Void) {
        guard orcaCloudAttempt != nil else { return } // closed in the meantime
        orcaCloudAttempt = nil
        orcaCloudBusy = true
        Task {
            do {
                try await signIn(orcaCloud)
            } catch {
                FirebaseTelemetry.logEvent("orca_cloud_sign_in_failed", parameters: ["method": method, "platform": "ios"])
                orcaCloudBusy = false
                orcaCloudError = error is URLError
                    ? Self.orcaCloudProblem(error) : String(localized: "Signing in to Orca Cloud didn’t work. Please try again.")
                return
            }
            FirebaseTelemetry.logEvent("orca_cloud_signed_in", parameters: ["method": method, "platform": "ios"])
            // The list of what was imported can't open while the login page is still closing.
            try? await Task.sleep(for: .milliseconds(700))
            orcaCloudBusy = false
            orcaCloudUpdate()
        }
    }

    /// Brings every profile of the account into the app, over the ones of the same name.
    func orcaCloudUpdate() {
        guard SliceEngine.isLoaded, !orcaCloudBusy, !importingProfiles else { return }
        orcaCloudBusy = true
        orcaCloudError = nil
        Task {
            do {
                let profiles = try await orcaCloud.profiles()
                if profiles.isEmpty {
                    orcaCloudError = String(localized: "No profiles in your Orca Cloud account yet. Sign in to Orca Cloud in OrcaSlicer on your computer, and it uploads your own profiles.")
                } else {
                    let result = await Task.detached(priority: .userInitiated) { Self.importCloudProfiles(profiles) }.value
                    FirebaseTelemetry.logEvent("profiles_imported", parameters: [
                        "source": "orca_cloud", "imported": String(result.imported.count),
                        "skipped": String(result.skipped.count), "platform": "ios",
                    ])
                    showImported(result, source: "orca_cloud")
                }
            } catch {
                NSLog("[OrcaCloud] no profiles: \(error)")
                orcaCloudError = Self.orcaCloudProblem(error)
            }
            orcaCloudAccount = await orcaCloud.session?.name
            orcaCloudBusy = false
        }
    }

    /// The profiles that are already here stay.
    func orcaCloudSignOut() {
        orcaCloudAccount = nil
        orcaCloudError = nil
        Task { await orcaCloud.signOut() }
    }

    private static func orcaCloudProblem(_ error: Error) -> String {
        switch error as? OrcaCloud.Problem {
        case .signedOut: String(localized: "Your Orca Cloud sign-in has ended. Please sign in again.")
        case .http(let code): String(localized: "Orca Cloud answered with an error (\(code)). Please try again later.")
        default: String(localized: "Couldn’t reach Orca Cloud. Check your internet connection and try again.")
        }
    }

    nonisolated private static func importCloudProfiles(_ profiles: [OrcaCloud.Profile]) -> ImportedProfiles.ImportResult {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("orca_cloud", isDirectory: true)
        try? fm.removeItem(at: folder)
        defer { try? fm.removeItem(at: folder) }
        let paths = profiles.enumerated().compactMap { index, profile -> String? in
            // A folder each: a printer and a filament can have the same name.
            let dir = folder.appendingPathComponent(String(index), isDirectory: true)
            let name = profile.name.prefix(80).map { "/\n\0".contains($0) ? "_" : String($0) }.joined()
            let file = dir.appendingPathComponent(name)
            do {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                try profile.json.write(to: file)
                return file.path
            } catch {
                return nil
            }
        }
        return ImportedProfiles.result(fromJSON: SliceEngine.importPresets(paths))
    }

    nonisolated private static func importFiles(_ urls: [URL]) -> ImportedProfiles.ImportResult {
        let fm = FileManager.default
        let folder = fm.temporaryDirectory.appendingPathComponent("profile_import", isDirectory: true)
        try? fm.removeItem(at: folder)
        defer { try? fm.removeItem(at: folder) }
        var unread: [ImportedProfiles.Skipped] = []
        var paths: [String] = []
        for (index, url) in urls.enumerated() {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            // A folder each: two picks can have the same name.
            let dir = folder.appendingPathComponent(String(index), isDirectory: true)
            let name = url.lastPathComponent.replacingOccurrences(of: "\n", with: " ")
            let copy = dir.appendingPathComponent(name)
            do {
                try fm.createDirectory(at: dir, withIntermediateDirectories: true)
                try fm.copyItem(at: url, to: copy)
                paths.append(copy.path)
            } catch {
                unread.append(ImportedProfiles.Skipped(name: name, reason: .unreadable))
            }
        }
        var result = ImportedProfiles.result(fromJSON: SliceEngine.importPresets(paths))
        result.skipped = unread + result.skipped
        return result
    }

    private func refreshImportedProfiles() {
        let imported = SliceEngine.importedPresets()
        Self.importedMachines = Self.parseMachines(ImportedProfiles.machines(fromJSON: imported))
        importedProfiles = ImportedProfiles.items(fromJSON: imported)
        printerProfiles = Self.stringArray(fromJSON: SliceEngine.printers())
        printerOptionsMemo = nil
        nozzleSizesMemo = nil
    }

    func deleteImportedProfile(_ item: ImportedProfiles.Item) {
        guard SliceEngine.deleteImportedPreset(item) else { return }
        refreshImportedProfiles()
        guard item.kind == .printer, config.printer == item.name else {
            if let current = config.printer { setSetupPrinter(current, persistForPrinter: false) }
            return
        }
        let connected = printerVM.selectedPrinter
        let next = PrinterProfileMatcher.findProfile(
            model: connected?.model ?? "",
            nozzle: selectedNozzle,
            catalog: printerProfiles,
            name: connected?.name ?? "",
            currentProfile: connected == nil ? defaultProfile : nil,
            isKlipperProtocol: connected?.localProtocol == .moonraker,
            isOctoPrintProtocol: connected?.lanProtocol == .octoprint
        )
        if let next { setSetupPrinter(next) }
    }

    /// What the app starts with when no printer was ever picked.
    private var defaultProfile: String? {
        printerProfiles.first {
            $0.localizedCaseInsensitiveContains("Centauri Carbon 2") && $0.contains("0.4") && !$0.contains("+")
        }
    }

    func setSetupPrinter(_ profile: String, persistForPrinter: Bool = true) {
        guard SliceEngine.selectPrinter(profile) else { return }
        home.slicerProfile = profile
        UserDefaults.standard.set(profile, forKey: Prefs.printer)
        if persistForPrinter, let printer = printerVM.selectedPrinter {
            UserDefaults.standard.set(profile, forKey: printerProfilePrefKey(for: printer))
        }
        let compatProcs = Self.stringArray(fromJSON: SliceEngine.compatibleProcesses())
        processProfiles = compatProcs.isEmpty ? Self.stringArray(fromJSON: SliceEngine.processes()) : compatProcs
        let compatFils = Self.stringArray(fromJSON: SliceEngine.compatibleFilaments())
        filamentProfiles = compatFils.isEmpty ? Self.stringArray(fromJSON: SliceEngine.filaments()) : compatFils
        if let currentProc = setupProcess, !processProfiles.contains(currentProc) {
            setSetupProcess(nil)
        }
        if let nozzle = Self.importedMachines[Self.normalizeProfileName(profile)]?.nozzle
            ?? PrinterProfileMatcher.extractNozzleSize(profile) ?? Self.nozzleDiameter(in: profile),
           nozzle != selectedNozzle {
            selectedNozzle = nozzle
            UserDefaults.standard.set(nozzle, forKey: Prefs.nozzle)
        }
        mutate { $0.printer = profile }
        layOutParts()
        let opts = printSetupMaterials
        if setupMaterial == nil || !opts.contains(where: { $0.key == setupMaterial?.key }) {
            setupMaterial = opts.first
        }
    }

    /// Select a nozzle size for the active printer model (wired from Printer tab's Nozzle selector).
    func selectNozzle(_ nozzle: String) {
        selectedNozzle = nozzle
        UserDefaults.standard.set(nozzle, forKey: Prefs.nozzle)
        if let printer = printerVM.selectedPrinter {
            syncPrinterProfile(for: printer, preferNozzle: true)
        }
    }

    // MARK: - Multi-colour (AppViewModel.kt:2872-2925)

    /// `amsCapablePrinter()` - demo mode always has an AMS; otherwise the printer must have a filament
    /// report to read spools from (`supportMaterialAvailable()`).
    func amsCapablePrinter() -> Bool {
        if printerVM.demoMode { return true }
        guard let selected = printerVM.selectedPrinter else { return false }
        guard let filament = printerVM.filament(for: selected) else { return false }
        // A Creality printer without a filament unit reports one spool, the one on its holder.
        return selected.localProtocol != .crealityWs || filament.trays.count > 1
    }

    /// `supportMaterialAvailable()` (AppViewModel.kt:3204) - true when the current printer can print
    /// supports from a separate filament (CC2 single-nozzle + Canvas, multi-extruder profiles, or
    /// CC1 reporting Canvas trays).
    func supportMaterialAvailable() -> Bool {
        let model = printerVM.selectedPrinter?.model ?? ""
        let printer = config.printer ?? ""
        let multiCapable =
            Self.extruderCount(for: printer) > 1
                || model.range(of: "Carbon 2", options: .caseInsensitive) != nil
                || model.range(of: "CC2", options: .caseInsensitive) != nil
                || printer.range(of: "Carbon 2", options: .caseInsensitive) != nil
        if multiCapable { return true }
        let isCarbon1 =
            (model.range(of: "Centauri Carbon", options: .caseInsensitive) != nil && !model.contains("2"))
                || (printer.range(of: "Centauri Carbon", options: .caseInsensitive) != nil && !printer.contains("2"))
        let isMoonraker = printerVM.selectedPrinter?.localProtocol == .moonraker
        return (isCarbon1 || isMoonraker) && printSetupMaterials.contains { $0.trayId != nil }
    }

    /// `activeSupportMaterial()` - the spool supports really print with on the current printer;
    /// nil = "same as model".
    var activeSupportMaterial: MaterialOption? {
        guard config.supportFilamentPreset != nil, supportMaterialAvailable() else { return nil }
        return resolveSupportMaterial(config, options: printSetupMaterials)
    }

    /// `isMultiColourActive()` - the model is multi-colour, the switch is on, and the printer can do it.
    func isMultiColourActive() -> Bool {
        modelFilamentInfo?.isMultiColour == true && multiColourEnabled && amsCapablePrinter()
    }

    /// `reportedPrinterTrays()` - every Canvas/AMS tray the selected printer reports, sorted.
    func reportedPrinterTrays() -> [LoadedTray] {
        guard let selected = printerVM.selectedPrinter else { return [] }
        return printerVM.filament(for: selected)?.trays ?? []
    }

    /// `activeMultiColourAssignments()` - the resolved model-filament → spool table the mapping layer
    /// produces for the current file, printer and overrides.
    func activeMultiColourAssignments() -> [ResolvedFilamentAssignment] {
        guard let info = modelFilamentInfo, isMultiColourActive() else { return [] }
        return assignments(info, overrides: amsSlotOverrides)
    }

    private func assignments(_ info: ModelFilamentInfo, overrides: [Int: FilamentSlot]) -> [ResolvedFilamentAssignment] {
        let compatible = filamentProfiles
        let fallback = config.filament ?? compatible.first ?? ""
        return MultiColourMapping.resolveAssignments(
            modelFilaments: info.filaments,
            reportedTrays: reportedPrinterTrays(),
            compatiblePresets: compatible,
            overrides: overrides,
            fallbackPreset: fallback,
            trayProfileOverride: { [printer = config.printer ?? "", picks = spoolProfileOverrides] tray in
                picks[Self.spoolProfileKey(printer: printer, trayId: tray.trayId, canvasId: tray.canvasId,
                                           type: tray.type.isEmpty ? tray.name : tray.type)]
            }
        )
    }

    /// `setMultiColourEnabled(_:)` (`multi_colour_mode_toggled`)
    func setMultiColourEnabled(_ enabled: Bool) {
        multiColourEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: Prefs.multiColour)
    }

    /// `setAmsSlotForModelFilament(modelIndex:slot:)` (`ams_slot_mapped`) - one row of the mapping.
    func setAmsSlotForModelFilament(_ modelIndex: Int, slot: FilamentSlot) {
        amsSlotOverrides[modelIndex] = slot
    }

    /// `autoMatchAmsSlots()` - drop every override and let the mapping match colours again.
    func autoMatchAmsSlots() {
        amsSlotOverrides = [:]
    }

    // MARK: - A colour for a single part

    /// `partColourChoices()` - the spools ``setPartColour(_:spool:)`` can pick from; empty when the printer
    /// prints everything from one.
    func partColourChoices() -> [SpoolChoice] {
        guard amsCapablePrinter(), printerVM.demoMode || supportMaterialAvailable() else { return [] }
        let trays = reportedPrinterTrays()
        let slots = MultiColourMapping.availableSlots(reported: trays)
        guard slots.count > 1 else { return [] }
        let assigned = activeMultiColourAssignments().filter(\.used)
        let material = setupMaterialFilament()
        return slots.enumerated().map { i, slot in
            let tray = trays.first { $0.canvasId == slot.canvasId && $0.trayId == slot.trayId }
            // A printer that doesn't tell what is loaded: what prints from the spool says its colour.
            let known = assigned.isEmpty
                ? (slot == material.slot ? material.filament.colorHex : nil)
                : assigned.first { $0.slot == slot }?.spoolColorHex
            let type = tray.map { $0.type.isEmpty ? $0.name : $0.type } ?? ""
            let palette = MultiColourMapping.fallbackPalette
            return SpoolChoice(
                slot: slot,
                type: type.isEmpty ? material.filament.type : type,
                colorHex: MultiColourMapping.normalizeHex(tray?.colorHex) ?? known ?? palette[i % palette.count]
            )
        }
    }

    /// The spool a plate without colours prints from.
    private func setupMaterialFilament() -> PartColours.Material {
        let options = printSetupMaterials
        let material = options.first { $0.key == setupMaterial?.key } ?? options.first
        return PartColours.Material(
            filament: ModelFilament(
                index: 0,
                type: material?.spoolType ?? material?.label ?? "PLA",
                colorHex: MultiColourMapping.normalizeHex(material?.colorHex) ?? "#26A69A",
                preset: material?.profile ?? ""
            ),
            slot: FilamentSlot(
                canvasId: material?.canvasId ?? config.filamentCanvasId ?? 0,
                trayId: material?.trayId ?? config.filamentTrayId ?? 0
            )
        )
    }

    /// The spool the selected part prints from, or nil when that is several.
    func partSpool(_ index: Int, _ assignments: [ResolvedFilamentAssignment]) -> FilamentSlot? {
        guard isMultiColourActive() else { return setupMaterialFilament().slot }
        let filaments = mesh?.filamentsPerPart()
        let own = filaments.map { $0.indices.contains(index) ? $0[index] : [] } ?? [0]
        guard own.count == 1, assignments.indices.contains(own[0]) else { return nil }
        return assignments[own[0]].slot
    }

    /// The filaments raised text prints in, where it has one of its own.
    private var textFilaments: Set<Int> {
        Set(textStamps.filter { !$0.isEngrave && $0.extruder > 0 }.map { $0.extruder - 1 })
    }

    /// Shows `next`, the plate with a copy less, and forgets the colours only that one had.
    private func showWithColours(_ next: MeshData) {
        guard let info = modelFilamentInfo, mesh?.parts.contains(where: { $0.filament != nil }) == true else {
            mesh = next
            return
        }
        let last = next.parts.count == 1 ? next.parts[0].filament.flatMap { amsSlotOverrides[$0] } : nil
        show(PartColours.settled(
            PlateColours(mesh: next, info: info, slots: amsSlotOverrides),
            files: PlateFilaments(plateFiles).info, text: textFilaments
        ))
        // The one model left keeps its spool: that is the material now.
        if let last, let spool = printSetupMaterials.first(where: { $0.canvasId == last.canvasId && $0.trayId == last.trayId }) {
            setSetupMaterial(spool)
        }
    }

    private func show(_ plate: PlateColours) {
        amsSlotOverrides = plate.slots
        modelFilamentInfo = plate.info
        mesh = plate.mesh
    }

    /// `setPartColour` - print part `index` from `spool`, or in the colours its file has when that is nil.
    func setPartColour(_ index: Int, spool: SpoolChoice?) {
        guard let mesh, mesh.parts.count > 1, mesh.parts.indices.contains(index), !modelLoading else { return }
        let files = PlateFilaments(plateFiles).info
        let now = PlateColours(mesh: mesh, info: modelFilamentInfo, slots: amsSlotOverrides)
        let next: PlateColours
        if let spool {
            guard let picked = PartColours.pick(
                now, index: index, spool: spool, files: files, material: setupMaterialFilament(), text: textFilaments,
                slotsOf: { plate in plate.info.map { assignments($0, overrides: plate.slots).map(\.slot) } ?? [] }
            ) else { return }
            next = picked
            multiColourEnabled = true
        } else {
            next = PartColours.reset(now, index: index, files: files, text: textFilaments)
        }
        show(next)
        FirebaseTelemetry.logEvent(
            "part_colour_picked",
            parameters: [
                "own": String(spool == nil),
                "parts": String(mesh.parts.count),
                "filaments": String(next.info?.usedFilaments.count ?? 1),
            ]
        )
    }

    /// `setModelFilamentInfo(_:)` / `updateModelFilamentInfo(json)` - the file's declared filaments.
    func setModelFilamentInfo(_ info: ModelFilamentInfo?) {
        modelFilamentInfo = info
    }

    func updateModelFilamentInfo(json: String?, triExtruders: [Int]? = nil) {
        guard let json, !json.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            modelFilamentInfo = nil
            return
        }
        modelFilamentInfo = MultiColourMapping.parseInspectJson(json, triExtruders: triExtruders)
    }

    // MARK: - The Advanced sheet's overrides (AppViewModel.kt:1181-1441)

    /// `updateConfig(change)` - the single write path of what the user changes, for the open model and for
    /// the ones after it.
    private func mutate(_ change: (inout SliceConfig) -> Void) {
        change(&config)
        change(&ownConfig)
        let next = ownConfig
        let d = UserDefaults.standard
        d.set(next.supportEnabled, forKey: Prefs.supportEnabled)
        d.set(next.supportStyle, forKey: Prefs.supportStyle)
        d.set(next.supportOnPlateOnly, forKey: Prefs.supportOnPlateOnly)
        d.set(next.towerWallInModelMaterial, forKey: Prefs.towerWallInModelMaterial)
        d.set(next.adhesion, forKey: Prefs.adhesion)
        d.set(next.seamPosition, forKey: Prefs.seamPosition)
        d.set(next.ironing, forKey: Prefs.ironing)
        if let nt = next.nozzleTemp { d.set(nt, forKey: Prefs.nozzleTemp) } else { d.removeObject(forKey: Prefs.nozzleTemp) }
        if let bt = next.bedTemp { d.set(bt, forKey: Prefs.bedTemp) } else { d.removeObject(forKey: Prefs.bedTemp) }
        if let m = next.flushMultiplier { d.set(m, forKey: Prefs.flushMultiplier) } else { d.removeObject(forKey: Prefs.flushMultiplier) }
        if let pairs = encodeFlushPairs(next.flushPairs) { d.set(pairs, forKey: Prefs.flushPairs) } else { d.removeObject(forKey: Prefs.flushPairs) }
    }

    func setLayerHeight(_ value: Float?) { mutate { $0.layerHeight = value } }
    func setWallLoops(_ value: Int?) { mutate { $0.wallLoops = value } }
    func setTopShellLayers(_ value: Int?) { mutate { $0.topShellLayers = value } }
    func setBottomShellLayers(_ value: Int?) { mutate { $0.bottomShellLayers = value } }
    func setInfillDensity(_ value: Int?) { mutate { $0.infillDensity = value } }
    func setInfillPattern(_ value: String?) { mutate { $0.infillPattern = value } }
    func setAdhesion(_ value: String) { mutate { $0.adhesion = value } }
    func setBrimWidth(_ value: Int?) { mutate { $0.brimWidth = value } }
    func setSeamPosition(_ value: String) { mutate { $0.seamPosition = value } }
    func setIroning(_ value: Bool) { mutate { $0.ironing = value } }
    func setSupportEnabled(_ value: Bool) { mutate { $0.supportEnabled = value } }
    func setSupportStyle(_ value: String) { mutate { $0.supportStyle = value } }
    func setSupportOnPlateOnly(_ value: Bool) { mutate { $0.supportOnPlateOnly = value } }
    func setSupportThresholdAngle(_ value: Int?) { mutate { $0.supportThresholdAngle = value } }
    func setSupportZDistance(_ value: Float?) { mutate { $0.supportZDistance = value } }
    func setWallSpeed(_ value: Int?) { mutate { $0.wallSpeed = value } }
    func setInfillSpeed(_ value: Int?) { mutate { $0.infillSpeed = value } }
    func setTravelSpeed(_ value: Int?) { mutate { $0.travelSpeed = value } }
    func setNozzleTemp(_ value: Int?) {
        mutate { $0.nozzleTemp = value.map { min(max($0, TemperatureBounds.sliceNozzleMin), TemperatureBounds.nozzleMax) } }
    }
    func setBedTemp(_ value: Int?) {
        mutate { $0.bedTemp = value.map { min(max($0, TemperatureBounds.bedMin), TemperatureBounds.bedMax) } }
    }
    /// 1.0 (or less) clears the override, so the computed flush volumes apply unscaled.
    func setFlushMultiplier(_ value: Float?) { mutate { $0.flushMultiplier = value.flatMap { $0 > 1.0 ? $0 : nil } } }

    /// Edit one flush pair (mm³); nil puts the pair back on the computed volume.
    func setFlushPair(from fromHex: String, to toHex: String, volume: Int?) {
        guard let key = flushPairKey(fromHex, toHex) else { return }
        mutate {
            if let volume { $0.flushPairs[key] = min(max(volume, 0), maxFlushVolume) } else { $0.flushPairs.removeValue(forKey: key) }
        }
    }

    func clearFlushPairs() { mutate { $0.flushPairs = [:] } }

    /// The filaments the next slice would swap between, resolved with the same printer, filament plan
    /// and colours `startLiveSlice` / `buildSliceOverridesIni` use, or nil when it would print one
    /// filament (nothing to flush) or the colours are unknown.
    func flushSwapSet() -> FlushSwapSet? {
        let multi = activeMultiColourAssignments()
        guard let colours = swapColours(config, multiAssignments: multi) else { return nil }
        let printer = config.printer ?? printerProfiles.first ?? ""
        let primary = (setupMaterial ?? printSetupMaterials.first)?.profile ?? config.filament ?? filamentProfiles.first ?? ""
        guard !printer.isEmpty, !primary.isEmpty else { return nil }
        let plan = sliceFilamentPlan(primary: primary)
        guard plan.names.count == colours.count else { return nil }
        return FlushSwapSet(printer: printer, presets: plan.names, colours: colours)
    }

    /// The volumes the engine computes for `set` before edits (row = from, column = to), off the main actor.
    func computedFlushMatrix(_ set: FlushSwapSet) async -> [[Int]]? {
        await Task.detached(priority: .userInitiated) {
            SliceEngine.computeFlushMatrix(printerName: set.printer, filamentNames: set.presets, colours: set.colours)
        }.value
    }

    /// Lightweight pre-slice estimate of whether the prime tower fits beside the placed model
    /// (runs in < 1 ms without re-parsing the 3MF). Returns nil when presets or mesh are unavailable.
    func checkPrimeTowerFit() async -> SliceEngine.PrimeTowerFit? {
        guard let mesh else { return nil }
        guard let set = flushSwapSet() else { return SliceEngine.PrimeTowerFit(status: .ok) }
        let t = modelTransform
        let parts = mesh.partsForRendering
        let placedPoses: [ModelTransform]? = {
            guard let poses = partPoses, poses.count == parts.count, parts.count > 1 else { return nil }
            return poses
        }()
        let allowModelShift = self.allowModelShift
        let modelW: Float
        let modelD: Float
        let modelH: Float
        let offsetX: Float
        let offsetY: Float
        if let placedPoses {
            let included = parts.indices.map { !partsSkipped.contains($0) }
            guard let b = PartPlacement.unionBounds(parts, placedPoses, included: included) else { return nil }
            modelW = b.maxX - b.minX
            modelD = b.maxY - b.minY
            modelH = PartPlacement.printedHeightMm(parts, placedPoses, skipped: partsSkipped)
            // The layout is not centred on the plate in general; the check needs where it sits.
            offsetX = (b.minX + b.maxX) / 2
            offsetY = (b.minY + b.maxY) / 2
        } else {
            let ext = t.extents((mesh.maxX - mesh.minX) / 2, (mesh.maxY - mesh.minY) / 2, (mesh.maxZ - mesh.minZ) / 2)
            modelW = ext[0] * 2
            modelD = ext[1] * 2
            modelH = ext[2] * 2
            offsetX = t.offsetX
            offsetY = t.offsetY
        }
        let process = printSetupProcess(tier: setupQuality) ?? ""
        let overrides = buildSliceOverridesIni(printerName: set.printer)

        return await Task.detached(priority: .userInitiated) {
            SliceEngine.checkPrimeTowerFit(
                printerName: set.printer,
                filamentNames: set.presets,
                processName: process,
                overridesIni: overrides,
                multiColour: true,
                modelW: modelW,
                modelD: modelD,
                modelH: modelH,
                modelOffsetX: offsetX,
                modelOffsetY: offsetY,
                allowModelShift: allowModelShift
            )
        }.value
    }

    /// The `filament_colour` entries `buildSliceOverridesIni` writes for a swapping slice, in tool
    /// order: the flush editor keys its pairs by these. Nil for a one-filament slice, or a support
    /// slice with no colour for either spool (the slice writes none and the presets' colours apply).
    private func swapColours(_ cfg: SliceConfig, multiAssignments: [ResolvedFilamentAssignment]) -> [String]? {
        if multiAssignments.count > 1 {
            return multiAssignments.map { MultiColourMapping.normalizeHex($0.spoolColorHex) ?? "#26A69A" }
        }
        guard let support = activeSupportMaterial else { return nil }
        func normHex(_ raw: String?) -> String? {
            guard let raw, !raw.isEmpty else { return nil }
            return raw.hasPrefix("#") ? raw : "#\(raw)"
        }
        let modelC = normHex(cfg.filamentColor)
        let supportC = normHex(support.colorHex)
        if modelC == nil && supportC == nil { return nil }
        return [modelC ?? "#26A69A", supportC ?? "#B0BEC5"]
    }

    /// `setSupportMaterial(MaterialOption?)` - the spool support prints with.
    func setSupportMaterial(_ option: MaterialOption?) {
        mutate {
            if let option {
                $0.supportFilament = "2"
                $0.supportFilamentPreset = option.profile
                $0.supportFilamentColor = option.colorHex
                $0.supportFilamentTrayId = option.trayId
                $0.supportFilamentCanvasId = option.canvasId
                $0.supportFilamentType = option.spoolType
            } else {
                $0.supportFilament = nil
                $0.supportFilamentPreset = nil
                $0.supportFilamentColor = nil
                $0.supportFilamentTrayId = nil
                $0.supportFilamentCanvasId = nil
                $0.supportFilamentType = nil
            }
        }
    }

    /// `setSupportInterfaceOnly(_:)` - "Interface only" vs "Full support".
    func setSupportInterfaceOnly(_ value: Bool) {
        mutate { $0.supportInterfaceOnly = value }
    }

    /// `setTowerWallInModelMaterial(_:)` - one material for the prime tower's outer wall.
    func setTowerWallInModelMaterial(_ value: Bool) {
        mutate { $0.towerWallInModelMaterial = value }
    }

    /// `resetOverrides(vm)` (`AdvancedSettings.kt:393`) - back to "the preset decides everything".
    /// Support stays as it was: switching it is a decision, not a default to clear.
    var customPresets: [CustomSlicePreset] { customPresetStore.presets }

    func saveCustomPreset(name: String) {
        customPresetStore.save(name: name, config: config)
    }

    func applyCustomPreset(_ preset: CustomSlicePreset) {
        mutate { $0 = preset.applied(to: $0) }
    }

    func deleteCustomPreset(_ preset: CustomSlicePreset) {
        customPresetStore.delete(preset.id)
    }

    func resetOverrides() {
        setLayerHeight(nil)
        setWallLoops(nil)
        setTopShellLayers(nil)
        setBottomShellLayers(nil)
        setInfillDensity(nil)
        setInfillPattern(nil)
        setAdhesion("auto")
        setBrimWidth(nil)
        setSeamPosition("aligned")
        setIroning(false)
        setWallSpeed(nil)
        setInfillSpeed(nil)
        setTravelSpeed(nil)
        setNozzleTemp(nil)
        setBedTemp(nil)
        setFlushMultiplier(nil)
        clearFlushPairs()
    }

    // MARK: - Poses (AppViewModel.kt:366-470)

    /// `setModelTransform(_:)` - the pose the preview accepted for a model with no part table.
    func setModelTransform(_ transform: ModelTransform) {
        modelTransform = transform
    }

    /// `resetModelTransform()` (AppViewModel.kt:390)
    func resetModelTransform() {
        modelTransform = ModelTransform()
        clearPartPoses()
    }

    /// A layout that hangs over the plate of the printer picked now moves to the middle as a whole, which
    /// keeps the pieces of a file together, and is packed when there is no room for it like that.
    /// `layOutParts(plateW, plateH)` (AppViewModel.kt)
    private func layOutParts() {
        let volume = plateVolume
        guard let mesh, mesh.parts.count >= 2, let current = partPoses, current.count == mesh.parts.count else { return }
        let printed = printedParts(mesh)
        func stands(_ poses: [ModelTransform]) -> Bool {
            PartPlacement.standOnPlate(mesh.parts, poses, included: printed, plateW: volume.width, plateH: volume.depth)
        }
        if stands(current) { return }
        let moved = PartPlacement.centerPartsOnPlate(
            mesh.parts, includedIndices: printed, plateW: volume.width, plateH: volume.depth, currentPoses: current
        )
        if stands(moved) {
            partsUserPlaced = false
            partPoses = moved
        } else {
            arrangeParts(plateW: volume.width, plateH: volume.depth)
        }
    }

    /// `arrangeParts(plateW, plateH)` (AppViewModel.kt:415)
    func arrangeParts(plateW: Float, plateH: Float) {
        guard let mesh, mesh.parts.count >= 2 else { return }
        let existing = partPoses.flatMap { $0.count == mesh.parts.count ? $0 : nil }
        let active = printedParts(mesh)
        partsUserPlaced = false
        if let existing, mesh.parts.fromSeveralFiles || mesh.parts.contains(where: { $0.copyOf != nil }) {
            partPoses = PartCopies.blockPoses(mesh.parts, existing, included: active, plateW: plateW, plateH: plateH)
                ?? PartPlacement.centerPartsOnPlate(mesh.parts, includedIndices: active, plateW: plateW, plateH: plateH, currentPoses: existing)
        } else if !active.isEmpty && active.count < mesh.parts.count {
            partPoses = PartPlacement.packedSubsetPoses(mesh.parts, includedIndices: active, plateW: plateW, plateH: plateH, currentPoses: existing)
                ?? PartPlacement.centerPartsOnPlate(mesh.parts, includedIndices: active, plateW: plateW, plateH: plateH, currentPoses: existing)
        } else if let existing, existing.contains(where: { $0 != ModelTransform(offsetX: $0.offsetX, offsetY: $0.offsetY) }) {
            // The file's own layout knows nothing of a piece the user turned or sized.
            partPoses = PartPlacement.packedPoses(mesh.parts, plateW: plateW, plateH: plateH, currentPoses: existing)
                ?? PartPlacement.defaultPoses(mesh, plateW: plateW, plateH: plateH)
        } else {
            partPoses = PartPlacement.defaultPoses(mesh, plateW: plateW, plateH: plateH)
        }
    }

    /// Switches which build plate of a multi-plate `.3mf` is active (passing `nil` includes all parts).
    func selectModelPlate(_ plateIndex: Int?, plateW: Float, plateH: Float) {
        guard let mesh, modelPlates.count >= 2, mesh.parts.count >= 2 else { return }
        guard let plateIndex else {
            selectedPlateIndex = nil
            partsSkipped = []
            selectedPart = 0
            arrangeParts(plateW: plateW, plateH: plateH)
            return
        }
        guard modelPlates.indices.contains(plateIndex) else { return }
        let plate = modelPlates[plateIndex]
        selectedPlateIndex = plateIndex
        partsSkipped = Set(mesh.parts.indices.filter { !plate.partIndices.contains($0) })
        selectedPart = plate.partIndices.min() ?? 0
        let existing = partPoses.flatMap { $0.count == mesh.parts.count ? $0 : nil }
        partsUserPlaced = false
        partPoses = PartPlacement.centerPartsOnPlate(
            mesh.parts,
            includedIndices: plate.partIndices,
            plateW: plateW,
            plateH: plateH,
            currentPoses: existing
        )
    }

    /// Computes & persists the next plate action when starting a print of a multi-plate `.3mf`.
    func recordNextPlateForActivePrint() {
        let next = NextPlateStore.computeNext(
            modelPath: modelPath,
            plates: modelPlates,
            currentPlateIndex: selectedPlateIndex
        )
        nextPlateAfterPrint = next
        NextPlateStore.save(next)
    }

    /// Reopens the multi-plate `.3mf` with the next plate pre-selected.
    func openNextPlateAfterPrint() {
        guard let next = nextPlateAfterPrint,
              FileManager.default.fileExists(atPath: next.modelPath)
        else { return }
        pendingInitialPlateIndex = next.nextPlateIndex
        clearNextPlate()
        if home.modelPath == next.modelPath, modelPlates.indices.contains(next.nextPlateIndex) {
            let vol = plateVolume
            pendingInitialPlateIndex = nil
            selectModelPlate(next.nextPlateIndex, plateW: vol.width, plateH: vol.depth)
        } else {
            home.selectModel(at: URL(fileURLWithPath: next.modelPath))
        }
    }

    func clearNextPlate() {
        nextPlateAfterPrint = nil
        NextPlateStore.clear()
    }

    /// `applyProjectPrintSettings(ps)` - goes back to the user's own settings and puts those embedded in the
    /// open `.3mf`, if it has any, on top. They leave with it.
    private func applyProjectPrintSettings(_ ps: ProjectPrintSettings?) {
        var cfg = ownConfig
        if let ps {
            cfg.supportEnabled = ps.supportEnabled ?? false
            cfg.supportStyle = ps.supportStyle ?? "grid"
            cfg.layerHeight = ps.layerHeight(for: Float(selectedNozzle) ?? 0.4)
            cfg.wallLoops = ps.wallLoops
            cfg.topShellLayers = ps.topShellLayers
            cfg.bottomShellLayers = ps.bottomShellLayers
            cfg.infillDensity = ps.infillDensity
            cfg.infillPattern = ps.infillPattern
            cfg.adhesion = ps.adhesion ?? "auto"
            cfg.brimWidth = ps.brimWidth?.wholeNumber
            cfg.seamPosition = ps.seamPosition ?? "aligned"
            cfg.ironing = ps.ironing ?? false
            cfg.supportOnPlateOnly = ps.supportOnPlateOnly ?? false
            cfg.supportThresholdAngle = ps.supportThresholdAngle
            cfg.supportZDistance = ps.supportZDistance
            cfg.wallSpeed = ps.wallSpeed
            cfg.infillSpeed = ps.infillSpeed
            cfg.travelSpeed = ps.travelSpeed
        }
        config = cfg
        setupPlate = Self.ownPlate
        if let rawBed = ps?.bedType {
            if rawBed.localizedCaseInsensitiveContains("textured") {
                setupPlate = "Textured"
            } else if rawBed.localizedCaseInsensitiveContains("smooth")
                || rawBed.localizedCaseInsensitiveContains("high temp")
                || rawBed.localizedCaseInsensitiveContains("engineering")
                || rawBed.localizedCaseInsensitiveContains("cool") {
                setupPlate = "Smooth"
            }
        }
    }

    /// `fitModelToPlate(plateW, plateH, plateZ)` - scale and centre the model, or all printed pieces of a
    /// plate laid out piece by piece, so it fits the build volume.
    func fitModelToPlate(_ volume: PrintVolume) {
        guard let mesh else { return }
        if let poses = partPoses, mesh.parts.count > 1, poses.count == mesh.parts.count {
            if let fitted = PartPlacement.fitAllToPlate(
                mesh, poses: poses, skipped: partsSkipped,
                plateW: volume.width, plateH: volume.depth, plateZ: volume.height
            ) {
                partPoses = fitted
            }
            return
        }
        setModelTransform(modelTransform.fittedToPlate(
            halfX: (mesh.maxX - mesh.minX) / 2, halfY: (mesh.maxY - mesh.minY) / 2, halfZ: (mesh.maxZ - mesh.minZ) / 2,
            plateW: volume.width, plateD: volume.depth, plateH: volume.height
        ))
    }

    /// The printer's build volume, as print setup shows it.
    private var plateVolume: PrintVolume {
        Self.printVolume(for: config.printer ?? "") ?? PrintVolume(width: 256, depth: 256, height: 256)
    }

    /// The pieces this print puts on the plate, by index.
    private func printedParts(_ mesh: MeshData) -> Set<Int> {
        Set(mesh.parts.indices.filter { !partsSkipped.contains($0) })
    }

    /// `layoutWithPose` - the plate with piece `index` in `pose`, for the pose sheet to check before
    /// `setPartPose` makes it so. Nil for an unknown piece, or when the copies and models the app laid out
    /// would no longer fit next to each other (see `PartCopies.posing`).
    func layoutWithPose(_ index: Int, _ pose: ModelTransform, plateW: Float, plateH: Float) -> [ModelTransform]? {
        guard let mesh, let poses = partPoses, poses.count == mesh.parts.count, poses.indices.contains(index)
        else { return nil }
        return PartCopies.posing(
            mesh.parts, poses, index: index, as: pose,
            printed: printedParts(mesh), handPlaced: partsUserPlaced, plateW: plateW, plateH: plateH
        )
    }

    /// True while the plate holds nothing but loose pieces (`PartCopies.areLoose`), where the app put them.
    var laidOutByApp: Bool {
        guard let mesh, !partsUserPlaced else { return false }
        return PartCopies.areLoose(mesh.parts, printed: printedParts(mesh))
    }

    /// `setPartPose` - pose one piece.
    func setPartPose(_ index: Int, _ pose: ModelTransform, plateW: Float, plateH: Float) {
        guard let was = partPoses.flatMap({ $0.indices.contains(index) ? $0[index] : nil }),
              let next = layoutWithPose(index, pose, plateW: plateW, plateH: plateH)
        else { return }
        if was.offsetX != pose.offsetX || was.offsetY != pose.offsetY {
            partsUserPlaced = true
        }
        partPoses = next
    }

    /// `duplicatePart` - put one more copy of piece `index` on the plate, turned, sized and lettered like
    /// it, and select it. A plain model becomes a plate of pieces this way. False, and nothing changes,
    /// when the plate has no room for it.
    func duplicatePart(_ index: Int, plateW: Float, plateH: Float) -> Bool {
        guard let mesh else { return false }
        let parts = mesh.partsForRendering
        guard parts.indices.contains(index), !partsSkipped.contains(index), parts.count < PartCopies.maxParts
        else { return false }
        let wasOnePiece = parts.count < 2
        let poses: [ModelTransform]
        if wasOnePiece {
            poses = [modelTransform]
        } else if let current = partPoses, current.count == parts.count {
            poses = current
        } else {
            return false
        }
        let handPlaced = !allowModelShift
        // `meshGeneration` stays as it is: the triangles, and with them the text surface, are the same.
        let next = PartCopies.adding(copyOf: index, to: mesh)
        let copy = next.parts.count - 1
        guard let layout = PartCopies.placingNew(
            next.parts, poses, like: index,
            printed: printedParts(next), handPlaced: handPlaced, plateW: plateW, plateH: plateH
        ) else { return false }

        self.mesh = next
        partPoses = layout
        // Packed again for lack of a free spot: the layout is the app's from here on.
        partsUserPlaced = handPlaced && Array(layout.dropLast()) == poses
        selectPart(copy)
        let source = PartCopies.source(of: copy, in: next.parts)
        modelPlates = modelPlates.enumerated().map { i, plate in
            let joins = selectedPlateIndex.map { $0 == i } ?? plate.partIndices.contains(source)
            return joins ? plate.holding(plate.partIndices.union([copy])) : plate
        }
        if wasOnePiece { moveTextStamps(to: 0) }
        copyTextStamps(from: index, to: copy)
        FirebaseTelemetry.logEvent(
            "part_duplicated",
            parameters: [
                "copies": String(PartCopies.family(of: copy, in: next.parts).count),
                "parts": String(next.parts.count),
            ]
        )
        return true
    }

    /// `removeCopy` - take copy `index` off the plate again. The file's own pieces stay in the list (they
    /// can be skipped), and a plain model without copies goes back to being one piece.
    func removeCopy(_ index: Int, plateW: Float, plateH: Float) {
        guard let mesh, mesh.parts.indices.contains(index), mesh.parts[index].copyOf != nil,
              var left = partPoses, left.count == mesh.parts.count
        else { return }
        let family = PartCopies.family(of: index, in: mesh.parts)
        let next = PartCopies.removing(copyAt: index, from: mesh)
        left.remove(at: index)
        for stamp in textStamps where stamp.partIndex == index { removeTextStamp(stamp.id) }

        if next.parts.count < 2 {
            var pose = left[0]
            if !partsUserPlaced {
                pose.offsetX = 0
                pose.offsetY = 0
            }
            showWithColours(next)
            clearPartPoses()
            modelTransform = pose
            moveTextStamps(to: -1)
            return
        }
        // The one before it in line, so "-" after "-" walks back through the copies.
        let selected = selectedPart == index ? family[(family.firstIndex(of: index) ?? 1) - 1] : selectedPart
        partsSkipped = Set(partsSkipped.compactMap { PartCopies.index($0, afterRemoving: index) })
        showWithColours(next)
        let printed = printedParts(next)
        if !partsUserPlaced, PartCopies.areLoose(next.parts, printed: printed),
           let block = PartCopies.blockPoses(next.parts, left, included: printed, plateW: plateW, plateH: plateH) {
            left = block
        }
        partPoses = left
        selectPart(PartCopies.index(selected, afterRemoving: index) ?? 0)
        modelPlates = modelPlates.map { plate in
            plate.holding(Set(plate.partIndices.compactMap { PartCopies.index($0, afterRemoving: index) }))
        }
        renumberTextStamps { PartCopies.index($0, afterRemoving: index) }
    }

    /// `selectPart(_:)` (AppViewModel.kt:458)
    func selectPart(_ index: Int) {
        selectedPart = index
        if let poses = partPoses, poses.indices.contains(index) {
            modelTransform = poses[index]
        }
    }

    /// `setPartPrinted` - print this piece, or leave it off the plate.
    func setPartPrinted(_ index: Int, _ printed: Bool, plateW: Float, plateH: Float) {
        guard let mesh, mesh.parts.indices.contains(index) else { return }
        guard printed else {
            partsSkipped.insert(index)
            return
        }
        guard partsSkipped.remove(index) != nil, let poses = partPoses, poses.count == mesh.parts.count else { return }
        if let layout = PartCopies.bringingBack(
            mesh.parts, poses, index: index, printed: printedParts(mesh), plateW: plateW, plateH: plateH
        ) {
            partPoses = layout
        } else {
            arrangeParts(plateW: plateW, plateH: plateH)
        }
    }

    /// `setAllPartsPrinted` - print every piece, or leave every one off.
    func setAllPartsPrinted(_ printed: Bool, plateW: Float, plateH: Float) {
        guard let mesh, !mesh.parts.isEmpty else { return }
        if printed {
            for index in partsSkipped.sorted() { setPartPrinted(index, true, plateW: plateW, plateH: plateH) }
        } else {
            partsSkipped = Set(mesh.parts.indices)
        }
    }

    /// `clearPartPoses()` (AppViewModel.kt:463)
    func clearPartPoses() {
        partPoses = nil
        partsUserPlaced = false
        partsSkipped = []
        selectedPart = 0
    }

    /// `defaultPoses(mesh, plateW, plateH)` (`model/MeshPart.kt`)
    static func defaultPoses(for mesh: MeshData, plateW: Float, plateH: Float) -> [ModelTransform] {
        PartPlacement.defaultPoses(mesh, plateW: plateW, plateH: plateH)
    }

    // MARK: - Models joining and leaving the plate

    /// There is a plate for another model to join.
    var canAddToPlate: Bool { !plateFiles.isEmpty }

    /// The model all of the plate is from, or nil when several share it.
    var soleModelPath: String? { plateFiles.count > 1 ? nil : modelPath }

    /// The names of all the models this print puts on the plate, in about the length of one.
    var plateTitle: String? {
        guard plateFiles.count > 1 else { return modelPath.map { URL(fileURLWithPath: $0).deletingPathExtension().lastPathComponent } }
        let printed = mesh.map { mesh in Set(printedParts(mesh).map { mesh.parts[$0].file }) } ?? []
        let titles = plateFiles.indices.filter { printed.isEmpty || printed.contains($0) }.map { plateFiles[$0].title }
        var title = Self.deduplicate(titles).joined(separator: "_").prefix(Self.maxPlateTitle)
        while title.last == "_" || title.last?.isWhitespace == true { title.removeLast() }
        return String(title)
    }

    private static let maxPlateTitle = 60
    /// Triangles the preview draws for the whole plate, and what a model that joins a full one still gets.
    private static let previewTriangles = 150_000
    private static let minAddedTriangles = 30_000

    /// Puts the model at `url` on the plate next to what is there, and selects it. The plate keeps its
    /// layout, its print settings and all that was done to it: like in OrcaSlicer, a file that is added
    /// brings its parts and their colours. When it can't be read the plate stays as it is.
    func addModel(_ url: URL) {
        let file = keepForPlate(url)
        joiningPaths.append(file.path)
        plateReport.asked = max(plateReport.asked, joiningPaths.count)
        addingToPlate = false
        if sliceOnScreen {
            waitingModels.append(file)
        } else {
            readAddedModel(file)
        }
    }

    /// `onModelsPicked` - files picked in one go, for one plate: the first is opened in place of what is there
    /// and the others join it, or all of them join the plate when they were picked for it. `leftOut` names
    /// what was picked along with them but is no model, or could not be read.
    func openTogether(_ files: [URL], leftOut: [String], toPlate: Bool) {
        openingTask?.cancel()
        pickedTogether = []
        for file in files { pickedTogether.append(keepForPlate(file)) }
        plateReport = PlateReport(asked: files.count + leftOut.count, notAdded: leftOut)
        let adding = toPlate && canAddToPlate
        FirebaseTelemetry.logEvent(
            "models_picked_together",
            parameters: ["models": String(files.count), "left_out": String(leftOut.count), "to_plate": String(adding)]
        )
        if pickedTogether.isEmpty || adding {
            addPickedModels()
            return
        }
        openingTask = Task {
            // One that can't be read leaves its place to the next.
            while let first = pickedTogether.first {
                home.selectModel(at: first)
                // Until they are all there, print setup has something to wait for.
                if pickedTogether.count > 1 { addingModel = pickedTogether[1].deletingPathExtension().lastPathComponent }
                await home.loading?.value
                if Task.isCancelled { return }
                guard home.modelPath == first.path else {
                    // Another model was opened in the meantime, or this one was discarded.
                    pickedTogether = []
                    return
                }
                pickedTogether.removeFirst()
                if !plateFiles.isEmpty { break }
                plateReport.notAdded.append(first.lastPathComponent)
            }
            addPickedModels()
        }
    }

    private func addPickedModels() {
        let files = pickedTogether
        pickedTogether = []
        for file in files { addModel(file) }
        if files.isEmpty { tellPlateReport() }
    }

    private func tellPlateReport() {
        if let message = plateReport.message { printerVM.cloudMessage = message }
        plateReport = PlateReport()
    }

    /// The file at `url` can't be added. The plate stays as it is, and so does the search for another model.
    func refuseModel(_ url: URL) {
        trackRefused(url)
        printerVM.cloudMessage = String(localized: "Couldn't add \(url.lastPathComponent). The plate is unchanged.")
    }

    private func trackRefused(_ url: URL) {
        FirebaseTelemetry.logEvent(
            "model_add_failed",
            parameters: ["format": url.pathExtension.lowercased(), "models": String(plateFiles.count)]
        )
    }

    private func readAddedModel(_ file: URL) {
        let name = file.deletingPathExtension().lastPathComponent
        if addingModel == nil { addingModel = name }
        changePlate { [self] in
            addingModel = name
            let shown = (mesh?.indices.count ?? 0) / 3
            let budget = max(Self.previewTriangles - shown, Self.minAddedTriangles)
            let read = await Task.detached(priority: .userInitiated) { Self.readPlateFile(file, targetTriangles: budget) }.value
            if Task.isCancelled { return }
            if let read {
                let fits = await joinPlate(read)
                if Task.isCancelled { return }
                if !fits { plateReport.tooManyParts.append(file.lastPathComponent) }
            } else {
                trackRefused(file)
                plateReport.notAdded.append(file.lastPathComponent)
            }
            joiningPaths.removeAll { $0 == file.path }
            // The next one waits already: the plate is not ready in between.
            if joiningPaths.isEmpty {
                addingModel = nil
                tellPlateReport()
            }
        }
    }

    /// The model at `url` as it goes on a plate, or nil when there is nothing in it to print.
    private nonisolated static func readPlateFile(_ url: URL, targetTriangles: Int) -> PlateFile? {
        guard let mesh = SliceEngine.parsePreview(path: url.path, targetTriangles: targetTriangles) else { return nil }
        guard url.pathExtension.lowercased() == "3mf" else { return PlateFile(path: url.path, mesh: mesh) }
        return PlateFile(
            path: url.path,
            mesh: mesh,
            filaments: MultiColourMapping.parseInspectJson(SliceEngine.inspectModel(at: url.path), triExtruders: mesh.triExtruders),
            plates: mesh.parts.count > 1 ? ThreeMFPlateReader.read(url: url, expectedPartCount: mesh.parts.count) : []
        )
    }

    private func changePlate(_ change: @escaping @MainActor () async -> Void) {
        let before = plateTasks.last
        plateTasks.append(Task {
            await home.loading?.value
            await readTask?.value
            await before?.value
            if !Task.isCancelled { await change() }
        })
    }

    /// Another model took the place of everything on the plate, or it was discarded.
    private func stopAddingModels() {
        readTask?.cancel()
        readTask = nil
        plateTasks.forEach { $0.cancel() }
        plateTasks = []
        waitingModels = []
        joiningPaths = []
        addingModel = nil
        addingToPlate = false
    }

    /// Adds `file` to the plate. False, and nothing changes, when that makes more pieces than one print
    /// can hold.
    private func joinPlate(_ file: PlateFile) async -> Bool {
        while let mesh, !Task.isCancelled {
            let parts = mesh.partsForRendering
            guard parts.count + file.mesh.partsForRendering.count <= PartCopies.maxParts else { return false }
            let files = plateFiles + [file]
            let (filaments, change) = await Task.detached(priority: .userInitiated) {
                let filaments = PlateFilaments(files)
                return (filaments, PlateMesh.rebuild(parts, files: filaments.sources(files)) { $0 })
            }.value
            if Task.isCancelled { break }
            // A copy made or taken off in the meantime is not in there yet.
            if self.mesh != mesh { continue }
            placeAddedModel(file, before: mesh, filaments: filaments, change: change)
            break
        }
        return true
    }

    /// `file` has joined the plate: `change` is the new plate, `before` the mesh it had.
    private func placeAddedModel(_ file: PlateFile, before: MeshData, filaments: PlateFilaments, change: PlateMesh.Change) {
        let plateW = plateVolume.width
        let plateH = plateVolume.depth
        let (colours, filamentNow) = PartColours.afterChange(
            was: PlateColours(mesh: before, info: modelFilamentInfo, slots: amsSlotOverrides), mesh: change.mesh,
            before: PlateFilaments(plateFiles), after: filaments,
            material: setupMaterialFilament(), text: textFilaments
        ) { $0 }
        let parts = colours.mesh.parts
        let own = parts.indices.filter { parts[$0].file == plateFiles.count }
        // Of a file with several build plates the first one, as when it is opened on its own.
        let firstPlate = file.plates.count > 1 ? file.plates.first { !$0.partIndices.isEmpty } : nil
        let added = firstPlate.map { Set($0.partIndices.map { own[0] + $0 }) } ?? Set(own)
        let skipped = Set(partsSkipped.compactMap(change.now))

        let wasOnePiece = before.partsForRendering.count < 2
        let handPlaced = !allowModelShift
        let was = wasOnePiece ? [modelTransform] : partPoses.flatMap { $0.count == before.parts.count ? $0 : nil }
        var standing = [ModelTransform](repeating: ModelTransform(), count: parts.count)
        if let was {
            for (i, pose) in was.enumerated() { if let now = change.now(i) { standing[now] = pose } }
        } else {
            let old = Set(parts.indices).subtracting(own).subtracting(skipped)
            standing = PartPlacement.centerPartsOnPlate(parts, includedIndices: old, plateW: plateW, plateH: plateH)
        }
        let laidOut = PartPlacement.centerPartsOnPlate(
            parts, includedIndices: added, plateW: plateW, plateH: plateH, currentPoses: standing
        )
        let printed = Set(parts.indices).subtracting(own).union(added).subtracting(skipped)
        let placed = PartCopies.placingModel(
            parts, laidOut, added: added, printed: printed, handPlaced: handPlaced, plateW: plateW, plateH: plateH
        )
        let layout = placed ?? laidOut

        plateFiles.append(file)
        show(colours)
        meshGeneration += 1
        partPoses = layout
        partsSkipped = skipped.union(placed == nil ? Set(own) : Set(own).subtracting(added))
        // Packed again for lack of a free spot: the layout is the app's from here on.
        partsUserPlaced = handPlaced && was?.indices.compactMap(change.now).allSatisfy { layout[$0] == standing[$0] } == true
        selectPart(added.min() ?? own[0])
        let shownPlate = selectedPlateIndex ?? 0
        modelPlates = modelPlates.enumerated().map { i, plate in
            let kept = Set(plate.partIndices.compactMap(change.now))
            return plate.holding(i == shownPlate ? kept.union(added) : kept)
        }
        if wasOnePiece { moveTextStamps(to: 0) } else { renumberTextStamps(change.now) }
        renumberTextFilaments(filamentNow)
        if placed == nil {
            plateReport.noRoom.append(file.title)
        }
        FirebaseTelemetry.logEvent(
            "model_added_to_plate",
            parameters: [
                "format": URL(fileURLWithPath: file.path).pathExtension.lowercased(),
                "models": String(plateFiles.count),
                "parts": String(parts.count),
                "fits": String(placed != nil),
                "multi_colour": String(colours.info?.isMultiColour == true),
            ]
        )
    }

    /// Takes one of `plateFiles` off the plate again, with its copies and the text on them. When the first
    /// one goes, the next takes its place and brings its print settings, as if it had been opened on its own.
    func removeFromPlate(_ id: PlateFile.ID) {
        changePlate { [self] in
            while let mesh, plateFiles.count > 1, let index = plateFiles.firstIndex(where: { $0.id == id }) {
                let parts = mesh.partsForRendering
                let left = plateFiles.filter { $0.id != id }
                let (filaments, change, settings) = await Task.detached(priority: .userInitiated) {
                    let filaments = PlateFilaments(left)
                    return (
                        filaments,
                        PlateMesh.rebuild(parts, files: filaments.sources(left)) { PartCopies.index($0, afterRemoving: index) },
                        ProjectSettingsReader.read(url: URL(fileURLWithPath: left[0].path))
                    )
                }.value
                if Task.isCancelled { return }
                if self.mesh != mesh { continue }
                closeUpPlate(without: index, filaments: filaments, change: change)
                if index == 0 { applyProjectPrintSettings(settings) }
                return
            }
        }
    }

    /// File `index` has left the plate: `change` is the plate without it.
    private func closeUpPlate(without index: Int, filaments: PlateFilaments, change: PlateMesh.Change) {
        for stamp in textStamps where change.now(stamp.partIndex) == nil { removeTextStamp(stamp.id) }
        let (colours, filamentNow) = PartColours.afterChange(
            was: PlateColours(mesh: change.mesh, info: modelFilamentInfo, slots: amsSlotOverrides), mesh: change.mesh,
            before: PlateFilaments(plateFiles), after: filaments,
            material: setupMaterialFilament(), text: textFilaments
        ) { PartCopies.index($0, afterRemoving: index) }
        let parts = colours.mesh.partsForRendering
        let poses = partPoses.flatMap { was -> [ModelTransform]? in
            guard was.count == change.moved.count else { return nil }
            var next = [ModelTransform](repeating: ModelTransform(), count: parts.count)
            for (i, pose) in was.enumerated() { if let now = change.now(i) { next[now] = pose } }
            return next
        }
        let selected = change.now(selectedPart)

        plateFiles.remove(at: index)
        home.modelPath = plateFiles[0].path
        let firstPlates = plateFiles[0].plates
        var skipped = Set(partsSkipped.compactMap(change.now))
        if skipped.count == parts.count {
            // Only what is gone was going to be printed.
            let shown = firstPlates.count > 1 ? firstPlates.first { !$0.partIndices.isEmpty }?.partIndices : nil
            skipped.subtract(shown ?? Set(parts.indices.filter { parts[$0].file == 0 }))
        }
        let printed = Set(parts.indices).subtracting(skipped)

        show(colours)
        meshGeneration += 1
        if parts.count < 2 {
            var pose = poses?.first ?? ModelTransform()
            if !partsUserPlaced {
                pose.offsetX = 0
                pose.offsetY = 0
            }
            clearPartPoses()
            modelTransform = pose
            modelPlates = []
            selectedPlateIndex = nil
            moveTextStamps(to: -1)
        } else {
            if let poses, !partsUserPlaced {
                partPoses = PartCopies.closingUp(
                    parts, poses, printed: printed, plateW: plateVolume.width, plateH: plateVolume.depth
                )
            } else {
                partPoses = poses
            }
            partsSkipped = skipped
            selectPart(selected ?? printed.min() ?? 0)
            if index == 0 {
                let others = printed.filter { parts[$0].file != 0 || parts[$0].copyOf != nil }
                let shown = firstPlates.firstIndex { printed.subtracting(others).isSubset(of: $0.partIndices) }
                selectedPlateIndex = firstPlates.count > 1 ? shown : nil
                modelPlates = firstPlates.enumerated().map { i, plate in
                    i == (shown ?? 0) ? plate.holding(plate.partIndices.union(others)) : plate
                }
            } else {
                modelPlates = modelPlates.map { $0.holding(Set($0.partIndices.compactMap(change.now))) }
            }
            renumberTextStamps(change.now)
        }

        renumberTextFilaments(filamentNow)
        FirebaseTelemetry.logEvent(
            "model_removed_from_plate",
            parameters: ["models": String(plateFiles.count), "parts": String(parts.count)]
        )
    }

    // MARK: - Where the models on the plate are kept

    /// Every model on the plate has a numbered folder of its own in here.
    private static let plateFolder = URL.cachesDirectory.appending(path: "plate", directoryHint: .isDirectory)

    /// Clears out what earlier sessions left. Only the file whose next build plate is still to be printed
    /// (`nextPlateAfterPrint`) is needed again.
    private static func emptyPlateFolder(keeping path: String?) {
        let fm = FileManager.default
        for name in (try? fm.contentsOfDirectory(atPath: plateFolder.path)) ?? [] {
            let folder = plateFolder.appending(path: name)
            if path?.hasPrefix(folder.path + "/") != true { try? fm.removeItem(at: folder) }
        }
    }

    /// Where the model at `url` is kept while it is on the plate. Imports and downloads land under their
    /// own name in one folder each, where the next "cube.stl" takes the place of the one the slicer still
    /// has to read. What the library keeps stays there.
    func keepForPlate(_ url: URL) -> URL {
        let stays = url.path.hasPrefix(Self.plateFolder.path + "/")
            || home.browser.favoritesStore.entries.contains { $0.path == url.path }
        return stays ? url : moveToPlateFolder(url)
    }

    private func moveToPlateFolder(_ file: URL) -> URL {
        let inUse = plateFiles.map(\.path) + joiningPaths + pickedTogether.map(\.path)
            + [home.modelPath, nextPlateAfterPrint?.modelPath].compactMap { $0 }
        // The slicer is handed the added models one per line.
        let name = file.lastPathComponent.components(separatedBy: .newlines).joined(separator: " ")
        var number = 0
        var target = Self.plateFolder.appending(path: "0/\(name)")
        while inUse.contains(target.path) {
            number += 1
            target = Self.plateFolder.appending(path: "\(number)/\(name)")
        }
        let fm = FileManager.default
        try? fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? fm.removeItem(at: target)
        return (try? fm.moveItem(at: file, to: target)) == nil ? file : target
    }

    /// The library is about to delete the model at `path`. One that is on the plate moves out first and
    /// stays there.
    func keepWhatLibraryDeletes(_ path: String) {
        guard home.modelPath == path || plateFiles.contains(where: { $0.path == path }) else { return }
        let kept = moveToPlateFolder(URL(fileURLWithPath: path)).path
        if home.modelPath == path { home.modelPath = kept }
        for i in plateFiles.indices where plateFiles[i].path == path { plateFiles[i].path = kept }
    }

    // MARK: - 3D text stamps (AppViewModel.kt:386-568)

    @discardableResult
    func addTextStampFromHit(_ hit: SurfaceHit, defaultText: String = "TEXT", suggestedSizeMm: Float = 10) -> TextStamp {
        var stamp = TextStamp(id: nextTextStampId)
        nextTextStampId += 1
        stamp.partIndex = hit.partIndex
        stamp.text = defaultText
        stamp.fontId = TextFont.defaultId
        stamp.sizeMm = min(max(suggestedSizeMm, TextStamp.minSizeMm), 28)
        stamp.depthMm = 1.0
        stamp.mode = .engrave
        Self.applyHit(hit, to: &stamp)
        textStamps.append(stamp)
        selectedTextStampId = stamp.id
        rebuildTextStampMesh(stamp, debounceMs: 0)
        return stamp
    }

    func moveTextStampToHit(_ id: Int64, _ hit: SurfaceHit) {
        updateTextStamp(id) {
            Self.applyHit(hit, to: &$0)
            $0.shiftU = 0
            $0.shiftV = 0
        }
    }

    func updateTextStamp(_ id: Int64, _ transform: (inout TextStamp) -> Void) {
        guard let index = textStamps.firstIndex(where: { $0.id == id }) else { return }
        let prev = textStamps[index]
        var next = prev
        transform(&next)
        guard next != prev else { return }
        textStamps[index] = next
        // Everything but the filament changes the mesh: the text is wrapped onto the surface under
        // it, so moving, turning or nudging it reshapes it as well.
        var sameButFilament = prev
        sameButFilament.extruder = next.extruder
        if sameButFilament != next {
            rebuildTextStampMesh(next, debounceMs: 45)
        }
    }

    func selectTextStamp(_ id: Int64?) {
        selectedTextStampId = id
    }

    func removeTextStamp(_ id: Int64) {
        textMeshTasks.removeValue(forKey: id)?.cancel()
        textStamps.removeAll { $0.id == id }
        textMeshes.removeValue(forKey: id)
        textFits.removeValue(forKey: id)
        if selectedTextStampId == id {
            selectedTextStampId = textStamps.last?.id
        }
    }

    func clearTextStamps() {
        textMeshTasks.values.forEach { $0.cancel() }
        textMeshTasks.removeAll()
        let hadStamps = !textStamps.isEmpty || !textMeshes.isEmpty
        textStamps = []
        textMeshes = [:]
        textFits = [:]
        selectedTextStampId = nil
        if hadStamps {
            let builder = textPreviewBuilder
            Task.detached { await builder.clearSurface() }
        }
    }

    /// World-space Z of the direction `stamp`'s letters stick out in, under the current pose.
    func textStampWorldNormalZ(_ stamp: TextStamp) -> Float? {
        let pose: ModelTransform
        if let poses = partPoses, poses.indices.contains(stamp.partIndex) {
            pose = poses[stamp.partIndex]
        } else {
            pose = modelTransform
        }
        return TextFitAdvice.worldNormalZ(stamp: stamp, poseLinearRowMajor: pose.matrix3())
    }

    /// Fit warnings per stamp id, as the Text panel lists them.
    func textWarnings() -> [Int64: [TextFitWarning]] {
        var out: [Int64: [TextFitWarning]] = [:]
        for stamp in textStamps {
            out[stamp.id] = TextFitAdvice.warnings(
                stamp: stamp,
                fit: textFits[stamp.id],
                worldNormalZ: textStampWorldNormalZ(stamp)
            )
        }
        return out
    }

    /// Text problems that would visibly ruin the print (an engraving through the wall, raised letters
    /// the model would stand on, text mostly off its face): asked about before slicing, because the
    /// warnings in the Text panel are easy to miss once the panel is closed. `PrintSetupScreen.kt:156`.
    func blockingTextWarnings() -> [String] {
        // Every copy of a part carries the same text with the same problem: say it once.
        var seen: Set<String> = []
        return textStamps.flatMap { stamp in
            TextFitAdvice.warnings(stamp: stamp, fit: textFits[stamp.id], worldNormalZ: textStampWorldNormalZ(stamp))
                .filter(\.blocking)
                .map { "\"\(stamp.text)\": \($0.message)" }
        }.filter { seen.insert($0).inserted }
    }

    /// Posed overlay draws for the stamps on `mesh` (`ModelPreviewView.setTextOverlays`): the
    /// emboss filament colours are the spool colours of the active multi-colour assignments.
    func textOverlays(mesh: MeshData, poses: [ModelTransform], volume: PrintVolume) -> [TextOverlay3D] {
        guard !textStamps.isEmpty else { return [] }
        return TextOverlayGeometry.overlays(
            mesh: mesh,
            poses: poses,
            skipped: partsSkipped,
            volume: volume,
            stamps: textStamps,
            meshes: textMeshes,
            revisions: textMeshRevisions,
            selectedId: selectedTextStampId,
            modelColorHex: config.filamentColor ?? "#D94F3D",
            filamentPaletteHex: activeMultiColourAssignments().map(\.spoolColorHex)
        )
    }

    /// Hand the current stamps to the engine for the slice about to start (`PackedTextModifiers`).
    func applyTextModifiersForSlice() {
        SliceEngine.setTextModifiers(textStamps)
        let active = textStamps.filter { !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        if !active.isEmpty {
            FirebaseTelemetry.logEvent(
                "slice_with_text",
                parameters: [
                    "stamp_count": String(active.count),
                    "has_engrave": String(active.contains { $0.isEngrave }),
                    "has_emboss": String(active.contains { !$0.isEngrave }),
                ]
            )
        }
    }

    /// Where `stamp` sits on the loaded preview mesh, in the frame the preview draws it in: its
    /// part's pivot and triangles when it belongs to one, else the whole mesh.
    private func textPlacement(for stamp: TextStamp, mesh: MeshData) -> SliceEngine.TextPlacement {
        let matrix = stamp.localCenteredMatrix()
        if partPoses != nil, mesh.parts.indices.contains(stamp.partIndex) {
            let part = mesh.parts[stamp.partIndex]
            return SliceEngine.TextPlacement(
                localMatrix: matrix,
                pivotX: (part.minX + part.maxX) / 2,
                pivotY: (part.minY + part.maxY) / 2,
                pivotZ: (part.minZ + part.maxZ) / 2,
                indexOffset: part.indexOffset,
                indexCount: part.indexCount
            )
        }
        return SliceEngine.TextPlacement(
            localMatrix: matrix,
            pivotX: mesh.centerX,
            pivotY: mesh.centerY,
            pivotZ: mesh.centerZ,
            indexOffset: 0,
            indexCount: -1
        )
    }

    private func rebuildTextStampMesh(_ stamp: TextStamp, debounceMs: UInt64) {
        textMeshTasks.removeValue(forKey: stamp.id)?.cancel()
        if stamp.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            textMeshes.removeValue(forKey: stamp.id)
            textFits.removeValue(forKey: stamp.id)
            return
        }
        let surface = mesh
        let generation = meshGeneration
        let placement = surface.map { textPlacement(for: stamp, mesh: $0) }
        let builder = textPreviewBuilder
        textMeshTasks[stamp.id] = Task { [weak self] in
            if debounceMs > 0 {
                try? await Task.sleep(nanoseconds: debounceMs * 1_000_000)
                if Task.isCancelled { return }
            }
            let built = await builder.build(stamp: stamp, surface: surface, generation: generation, placement: placement)
            guard let self, !Task.isCancelled, self.textStamps.contains(where: { $0.id == stamp.id }) else { return }
            if let built {
                self.textMeshRevisionCounter += 1
                self.textMeshRevisions[stamp.id] = self.textMeshRevisionCounter
                self.textMeshes[stamp.id] = built.mesh
            } else {
                self.textMeshes.removeValue(forKey: stamp.id)
            }
            if let fit = built?.fit {
                self.textFits[stamp.id] = fit
            } else {
                self.textFits.removeValue(forKey: stamp.id)
            }
        }
    }

    /// Re-anchor every stamp when the model turns into a plate of pieces or back. The two frames can be a
    /// hair apart (the preview mesh is simplified, a piece keeps its authored box), so the text is wrapped
    /// onto the surface again.
    private func moveTextStamps(to partIndex: Int) {
        textStamps = textStamps.map { stamp in
            var moved = stamp
            moved.partIndex = partIndex
            return moved
        }
        textStamps.forEach { rebuildTextStampMesh($0, debounceMs: 0) }
    }

    /// Keep every stamp on its piece after the pieces were counted anew. The text itself stays as it is: it
    /// is wrapped onto the same triangles of the same piece.
    private func renumberTextStamps(_ now: (Int) -> Int?) {
        textStamps = textStamps.map { stamp in
            var moved = stamp
            moved.partIndex = now(stamp.partIndex) ?? 0
            return moved
        }
    }

    /// Keep raised text in its filament after they were numbered anew: `now` has the number each has.
    private func renumberTextFilaments(_ now: [Int: Int]) {
        textStamps = textStamps.map { stamp in
            guard stamp.extruder > 0 else { return stamp }
            var next = stamp
            next.extruder = now[stamp.extruder - 1].map { $0 + 1 } ?? 0
            return next
        }
    }

    /// Give piece `to` the text piece `from` carries. Each stamp can then be edited on its own.
    private func copyTextStamps(from: Int, to: Int) {
        for stamp in textStamps where stamp.partIndex == from {
            var copy = stamp
            copy.id = nextTextStampId
            copy.partIndex = to
            nextTextStampId += 1
            textStamps.append(copy)
            // Shown at once with the text as it is; the rebuild picks up an edit still under way.
            if let built = textMeshes[stamp.id] {
                textMeshRevisionCounter += 1
                textMeshRevisions[copy.id] = textMeshRevisionCounter
                textMeshes[copy.id] = built
                textFits[copy.id] = textFits[stamp.id]
            }
            rebuildTextStampMesh(copy, debounceMs: 0)
        }
    }

    private static func applyHit(_ hit: SurfaceHit, to stamp: inout TextStamp) {
        stamp.partIndex = hit.partIndex
        stamp.originX = hit.originX
        stamp.originY = hit.originY
        stamp.originZ = hit.originZ
        stamp.rightX = hit.rightX
        stamp.rightY = hit.rightY
        stamp.rightZ = hit.rightZ
        stamp.upX = hit.upX
        stamp.upY = hit.upY
        stamp.upZ = hit.upZ
        stamp.normalX = hit.normalX
        stamp.normalY = hit.normalY
        stamp.normalZ = hit.normalZ
    }

    // MARK: - Print volume and nozzle metadata (PrintSetupScreen.kt:1147-1224, AppViewModel.kt:2384-2460)

    /// Cached machine metadata (bed volume + extruder count) parsed across ALL bundled vendor
    /// directories under `profiles/*/machine/**/*.json`, resolving OrcaSlicer `inherits` chains.
    private struct BundledMachineMetadata: Sendable {
        let volume: PrintVolume?
        let extruderCount: Int
        /// The first nozzle, `0.4`: an imported profile's name need not say.
        var nozzle: String?
        var toolGcode: CosmosGcodeOverrides.ToolGcode?
        /// The slicer preset the maker starts with.
        var defaultProcess: String?
        /// The filament preset the maker starts with.
        var defaultFilament: String?
    }

    private static let bundledMachineMetadata: [String: BundledMachineMetadata] = {
        var result: [String: BundledMachineMetadata] = [
            "cc1-0.4xnozzle": BundledMachineMetadata(volume: PrintVolume(width: 256, depth: 256, height: 256), extruderCount: 1),
            "cc1-0.4+0.4nozzle": BundledMachineMetadata(volume: PrintVolume(width: 256, depth: 256, height: 256), extruderCount: 4),
        ]
        guard let resDir = SliceEngine.bundledResourcesDirectory() else { return result }
        let profilesRoot = resDir.appendingPathComponent("profiles", isDirectory: true)
        let fm = FileManager.default
        guard let vendorEntries = try? fm.contentsOfDirectory(
            at: profilesRoot,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else { return result }

        for vendorURL in vendorEntries {
            let machineDir = vendorURL.appendingPathComponent("machine", isDirectory: true)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: machineDir.path, isDirectory: &isDir), isDir.boolValue,
                  let enumerator = fm.enumerator(at: machineDir, includingPropertiesForKeys: nil) else { continue }

            var rawByName: [String: [String: Any]] = [:]
            for case let fileURL as URL in enumerator where fileURL.pathExtension.lowercased() == "json" {
                guard let data = try? Data(contentsOf: fileURL),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let name = obj["name"] as? String else { continue }
                rawByName[name] = obj
            }
            result.merge(parseMachines(rawByName)) { _, new in new }
        }
        return result
    }()

    /// The machines of the profiles the user imported, which are not in the app's bundle.
    private static var importedMachines: [String: BundledMachineMetadata] = [:]

    private static func machineMetadata(for profile: String) -> BundledMachineMetadata? {
        let key = normalizeProfileName(profile)
        return importedMachines[key] ?? bundledMachineMetadata[key]
    }

    /// One vendor's machine profiles by name, `inherits` followed within them.
    nonisolated private static func parseMachines(_ rawByName: [String: [String: Any]]) -> [String: BundledMachineMetadata] {
        var result: [String: BundledMachineMetadata] = [:]
        func resolve(_ name: String, key: String, depth: Int = 0) -> Any? {
            guard depth < 12, let obj = rawByName[name] else { return nil }
            if let val = obj[key] { return val }
            if let parent = obj["inherits"] as? String {
                return resolve(parent, key: key, depth: depth + 1)
            }
            return nil
        }

        for (name, obj) in rawByName {
            var volume: PrintVolume? = nil
            // A list of corners, or all of them in one text.
            let area = resolve(name, key: "printable_area")
            if let area = (area as? [String]) ?? (area as? String)?.components(separatedBy: ","), !area.isEmpty {
                var minX: Float = .greatestFiniteMagnitude
                var minY: Float = .greatestFiniteMagnitude
                var maxX: Float = -.greatestFiniteMagnitude
                var maxY: Float = -.greatestFiniteMagnitude
                for pt in area {
                    let parts = pt.split(whereSeparator: { $0 == "x" || $0 == "X" })
                    if parts.count == 2,
                       let x = Float(parts[0].trimmingCharacters(in: .whitespaces)),
                       let y = Float(parts[1].trimmingCharacters(in: .whitespaces)) {
                        minX = min(minX, x)
                        maxX = max(maxX, x)
                        minY = min(minY, y)
                        maxY = max(maxY, y)
                    }
                }
                let hStr = (resolve(name, key: "printable_height") as? String)
                    ?? (resolve(name, key: "printable_height") as? NSNumber)?.stringValue
                    ?? "256"
                let maxZ = Float(hStr) ?? 256
                if maxX > minX && maxY > minY && maxZ > 0 {
                    let offset = (resolve(name, key: "extruder_offset") as? [String])?.first?
                        .split(whereSeparator: { $0 == "x" || $0 == "X" })
                        .compactMap { Float($0.trimmingCharacters(in: .whitespaces)) } ?? []
                    volume = PrintVolume(
                        width: maxX - minX,
                        depth: maxY - minY,
                        height: maxZ,
                        originX: minX - (offset.count == 2 ? offset[0] : 0),
                        originY: minY - (offset.count == 2 ? offset[1] : 0)
                    )
                }
            }

            let singleMulti =
                "\(resolve(name, key: "single_extruder_multi_material") ?? "")" == "1"
                    || "\(resolve(name, key: "support_mms") ?? "")" == "1"
            let nozzleCount = (resolve(name, key: "nozzle_diameter") as? [Any])?.count ?? 1
            let extruders: Int
            if nozzleCount > 1 {
                extruders = nozzleCount
            } else if singleMulti {
                extruders = 4
            } else {
                extruders = 1
            }

            // Bambu's machines `include` their G-code from template files, which isn't followed here.
            var toolGcode: CosmosGcodeOverrides.ToolGcode?
            if obj["instantiation"] as? String == "true", resolve(name, key: "include") == nil, nozzleCount == 1,
               "\(resolve(name, key: "manual_filament_change") ?? "")" != "1",
               let start = resolve(name, key: "machine_start_gcode") as? String,
               let change = (resolve(name, key: "change_filament_gcode") ?? "") as? String {
                toolGcode = CosmosGcodeOverrides.ToolGcode(start: start, change: change)
            }
            result[normalizeProfileName(name)] =
                BundledMachineMetadata(
                    volume: volume,
                    extruderCount: extruders,
                    nozzle: (resolve(name, key: "nozzle_diameter") as? [Any])?.first.map { "\($0)" },
                    toolGcode: toolGcode,
                    defaultProcess: resolve(name, key: "default_print_profile") as? String,
                    defaultFilament: (resolve(name, key: "default_filament_profile") as? [String])?.first
                )
        }
        return result
    }

    /// Reads the bundled machine JSON across all vendors (with inheritance resolution) and falls
    /// back to 256×256×256 in callers when unknown.
    static func printVolume(for profile: String) -> PrintVolume? {
        machineMetadata(for: profile)?.volume
    }

    static func defaultProcess(for profile: String) -> String? {
        machineMetadata(for: profile)?.defaultProcess
    }

    /// Extruder / multi-material count from bundled machine metadata (e.g. 4 for Snapmaker U1 /
    /// Centauri Carbon 2 / AMS, 5 for Prusa XL 5T), with string fallback when metadata is absent.
    static func extruderCount(for profile: String) -> Int {
        let key = Self.normalizeProfileName(profile)
        if let meta = machineMetadata(for: profile), meta.extruderCount > 1 {
            return meta.extruderCount
        }
        if key.contains("+") || key.contains("carbon 2") || key.contains("cc2") {
            return 4
        }
        if let d = nozzleDiameter(in: key), key.contains("\(d)c nozzle") {
            return 4
        }
        return 1
    }

    /// `supportedNozzleSizes(model)` - the nozzles bundled profiles offer for a model.
    static func nozzleSizes(forModel model: String, in profiles: [String]? = nil) -> [String] {
        let all = profiles ?? stringArray(fromJSON: SliceEngine.printers())
        return PrinterProfileMatcher.nozzleSizesFor(model: model, catalog: all)
    }

    /// `findLocalProfile(model, nozzle)` - the engine profile for a machine + nozzle.
    static func localProfile(forModel model: String, nozzle: String, in profiles: [String]? = nil) -> String? {
        let all = profiles ?? stringArray(fromJSON: SliceEngine.printers())
        return PrinterProfileMatcher.findProfile(model: model, nozzle: nozzle, catalog: all)
    }

    /// `dualizeProfile(profile, model)` (AppViewModel.kt:3227) - the multi-material variant of a profile.
    static func dualizeProfile(_ profile: String, model: String) -> String? {
        let all = stringArray(fromJSON: SliceEngine.printers())
        let resolved = resolveSupportMachineProfile(profile: profile, model: model, availablePresets: all)
        return resolved == profile ? nil : resolved
    }

    // MARK: - Slicing (AppViewModel.kt:3125, :4182-4265)

    /// Full INI overrides assembled from `config`, `setupPlate`, multi-colour assignments, and
    /// printer protocol — matching Android `AppViewModel.kt:4182-4265` field for field.
    /// The engine's filament preset bundle for a slice (`AppViewModel.startSlice` `filamentArray`):
    /// one preset per model colour for a multi-colour print, model + support for dual-material
    /// support, otherwise just the model filament.
    func sliceFilamentPlan(primary: String) -> (names: [String], multiColour: Bool) {
        let multi = activeMultiColourAssignments()
        let multiColourActive = multi.count > 1
        if multiColourActive {
            return (multi.map { $0.preset.isEmpty ? primary : $0.preset }, true)
        }
        if let support = activeSupportMaterial {
            return ([primary, support.profile], false)
        }
        return ([primary], false)
    }

    /// The files the slicer loads behind `modelPath`, in plate order.
    var addedModels: [String] { plateFiles.dropFirst().map(\.path) }

    /// Where each file's own filaments are among those of the print, for several files in several colours or
    /// parts with a colour picked for them.
    var fileFilaments: [[Int]] {
        let renumbers = plateFiles.count > 1 || mesh?.parts.contains { $0.filament != nil } == true
        return renumbers && activeMultiColourAssignments().count > 1 ? PlateFilaments(plateFiles).places : []
    }

    func buildSliceOverridesIni(printerName: String) -> String {
        let cfg = config
        let multiAssignments = activeMultiColourAssignments()
        let multiColourActive = multiAssignments.count > 1
        let support = multiColourActive ? nil : activeSupportMaterial
        let dualSupport = support != nil

        var lines: [String] = []

        if cfg.supportEnabled {
            lines.append("enable_support=1")
            if cfg.supportStyle == "trees" {
                lines.append("support_type=tree(auto)")
                lines.append("support_style=organic")
                lines.append("tree_support_branch_distance_organic=2")
                lines.append("tree_support_branch_distance=2.5")
                lines.append("tree_support_wall_count=1")
                lines.append("tree_support_top_rate=20%")
                lines.append("tree_support_auto_brim=0")
            } else {
                lines.append("support_type=normal(auto)")
                if cfg.supportStyle == "snug" {
                    lines.append("support_style=snug")
                }
            }
            if dualSupport {
                let sup = buildSupportFilamentOverrides(
                    interfaceOnly: cfg.supportInterfaceOnly,
                    towerWallInModelMaterial: cfg.towerWallInModelMaterial
                ).trimmingCharacters(in: .newlines)
                if !sup.isEmpty { lines.append(sup) }
            } else {
                lines.append("support_filament=0")
                lines.append("support_interface_filament=0")
            }
            if let angle = cfg.supportThresholdAngle {
                lines.append("support_threshold_angle=\(angle)")
            }
            if let zDist = cfg.supportZDistance {
                lines.append("support_top_z_distance=\(zDist)")
                lines.append("support_bottom_z_distance=\(zDist)")
            }
            if cfg.supportOnPlateOnly {
                lines.append("support_on_build_plate_only=1")
            }
        } else {
            lines.append("enable_support=0")
        }

        if multiColourActive {
            let mc = MultiColourMapping.buildIniOverrides(
                multiAssignments,
                singleNozzle: true
            ).trimmingCharacters(in: .newlines)
            if !mc.isEmpty { lines.append(mc) }
        } else {
            func normHex(_ raw: String?) -> String? {
                guard let raw, !raw.isEmpty else { return nil }
                return raw.hasPrefix("#") ? raw : "#\(raw)"
            }
            let modelC = normHex(cfg.filamentColor)
            let supportC = normHex(support?.colorHex)
            if dualSupport && (modelC != nil || supportC != nil) {
                let m = modelC ?? "#26A69A"
                let s = supportC ?? "#B0BEC5"
                lines.append("filament_colour=\(m);\(s)")
                lines.append("filament_multi_colour=\(m);\(s)")
            } else if let modelC {
                lines.append("filament_colour=\(modelC)")
                lines.append("filament_multi_colour=\(modelC)")
            }
        }

        if let lh = cfg.layerHeight { lines.append("layer_height=\(lh)") }
        if let wl = cfg.wallLoops { lines.append("wall_loops=\(wl)") }
        if let ts = cfg.topShellLayers { lines.append("top_shell_layers=\(ts)") }
        if let bs = cfg.bottomShellLayers { lines.append("bottom_shell_layers=\(bs)") }
        if let inf = cfg.infillDensity { lines.append("sparse_infill_density=\(inf)%") }
        if let pat = cfg.infillPattern { lines.append("sparse_infill_pattern=\(pat)") }

        let adhesion = buildAdhesionOverrides(adhesion: cfg.adhesion, brimWidth: cfg.brimWidth)
            .trimmingCharacters(in: .newlines)
        if !adhesion.isEmpty { lines.append(adhesion) }

        lines.append("seam_position=\(cfg.seamPosition)")
        lines.append("ironing_type=\(cfg.ironing ? "top" : "no ironing")")

        if let ws = cfg.wallSpeed {
            lines.append("outer_wall_speed=\(ws)")
            lines.append("inner_wall_speed=\(ws)")
        }
        if let ispd = cfg.infillSpeed { lines.append("sparse_infill_speed=\(ispd)") }
        if let tspd = cfg.travelSpeed { lines.append("travel_speed=\(tspd)") }

        let activeFilamentCount = multiColourActive ? multiAssignments.count : (dualSupport ? 2 : 1)
        let temps = buildTemperatureOverrides(
            nozzleTemp: cfg.nozzleTemp,
            bedTemp: cfg.bedTemp,
            filamentCount: activeFilamentCount
        ).trimmingCharacters(in: .newlines)
        if !temps.isEmpty { lines.append(temps) }

        let flush = buildFlushOverrides(multiplier: cfg.flushMultiplier, swapsFilament: multiColourActive || dualSupport)
            .trimmingCharacters(in: .newlines)
        if !flush.isEmpty { lines.append(flush) }
        if let colours = swapColours(cfg, multiAssignments: multiAssignments) {
            let matrix = buildFlushMatrixOverride(colours: colours, pairs: cfg.flushPairs)
                .trimmingCharacters(in: .newlines)
            if !matrix.isEmpty { lines.append(matrix) }
        }

        lines.append("curr_bed_type=\(bedType(for: setupPlate))")

        if let sel = printerVM.selectedPrinter, sel.localProtocol == .moonraker {
            let isCosmos = CosmosGcodeOverrides.isCosmosTarget(
                lanProtocol: sel.lanProtocol,
                printerModel: sel.model,
                machineProfile: printerName
            )
            let hasAfc = !reportedPrinterTrays().isEmpty
            // Another printer that reports its spools gets the picked slots in its own G-code. Nil for
            // several nozzles, for machines whose filament is changed by hand, and for Bambu's.
            let ownGcode = hasAfc && spoolsAreInGcode
                ? Self.machineMetadata(for: printerName)?.toolGcode
                : nil
            let filamentCount = multiColourActive ? multiAssignments.count : (dualSupport ? 2 : 1)
            let slots = (hasAfc || multiColourActive || dualSupport) ? activePrintSlots(filamentCount: filamentCount, supportsUseTool1: dualSupport) : []
            let cosmosIni = CosmosGcodeOverrides.buildIniOverrides(
                isCosmos: isCosmos,
                hasAfc: hasAfc,
                multiColour: multiColourActive,
                dualSupport: dualSupport,
                slots: slots,
                filamentCount: filamentCount,
                ownGcode: ownGcode
            ).trimmingCharacters(in: .newlines)
            if !cosmosIni.isEmpty { lines.append(cosmosIni) }
        }
        // The Centauri Carbon 2 can only skip what the file names.
        if slicesForCc2(printerName) {
            lines.append("exclude_object=1")
        }

        return lines.joined(separator: "\n") + "\n"
    }

    /// Whether to prepare the file for `StockPartSkip`.
    func preparesPartSkip(printerName: String) -> Bool {
        slicesForCc2(printerName) && !Cc2CommunityApi.runs(onSerial: printerVM.selectedPrinter?.serial)
    }

    private func slicesForCc2(_ printerName: String) -> Bool {
        guard let sel = printerVM.selectedPrinter else { return false }
        return sel.localProtocol == .cc2Mqtt || (sel.isElegooCloud && printerName.hasPrefix("Elegoo Centauri Carbon 2 "))
    }

    /// Per-extruder hex colours for 3D preview (`[T0, T1, ...]`). Uses each mapped AMS/Canvas spool
    /// colour when multi-colour mapping is active, or the model's authored multi-filament colours.
    func previewExtruderColors(multiAssignments: [ResolvedFilamentAssignment]) -> [String] {
        if !multiAssignments.isEmpty {
            let maxIdx = multiAssignments.map(\.modelIndex).max() ?? 0
            var palette = [String](repeating: config.filamentColor ?? "#D94F3D", count: maxIdx + 1)
            for a in multiAssignments where a.modelIndex >= 0 && a.modelIndex < palette.count {
                let hex = a.spoolColorHex.isEmpty ? a.modelColorHex : a.spoolColorHex
                if !hex.isEmpty { palette[a.modelIndex] = hex }
            }
            return palette
        }
        if let info = modelFilamentInfo, info.isMultiColour {
            return info.filaments.map { $0.colorHex.isEmpty ? (config.filamentColor ?? "#D94F3D") : $0.colorHex }
        }
        return []
    }

    /// The spool each tool draws from by the settings and the open model: what a slice is made for, and
    /// the only answer for a file that kept no spools of its own (`filePrintSlots`).
    /// Mirrors Android `AppViewModel.kt currentPrintSlots()`. `filamentCount` is how many the file
    /// was sliced with (nil = unknown): a one-filament file has no tool 1, whatever support spool is
    /// saved by now. `supportsUseTool1` is whether its supports print with tool 1 (nil = unknown). The
    /// file decides that: supports can be switched off by the time it is printed, or were only on for a
    /// project that is closed again.
    func activePrintSlots(filamentCount: Int?, supportsUseTool1: Bool?) -> [PrintSlot] {
        let multi = filamentCount == 1 ? [] : activeMultiColourAssignments()
        if multi.count > 1 {
            return MultiColourMapping.toPrintSlots(multi)
        }
        let canvas = config.filamentCanvasId ?? 0
        // Local prints default to spool slot 0 when the user never picked a tray.
        guard let trayId = config.filamentTrayId ?? (selectedPrinter?.isLocal == true ? 0 : nil) else {
            return []
        }
        var slots: [PrintSlot] = [
            PrintSlot(t: 0, canvasId: canvas, trayId: trayId),
        ]
        if filamentCount != 1,
           supportsUseTool1 ?? config.supportEnabled,
           config.supportFilamentPreset?.isEmpty == false,
           supportMaterialAvailable() {
            slots.append(PrintSlot(
                t: 1,
                canvasId: config.supportFilamentCanvasId ?? canvas,
                trayId: config.supportFilamentTrayId ?? 1
            ))
        }
        return slots
    }

    // MARK: - The spools of a finished G-code (AppViewModel.kt fileSpools)

    /// The spools a slice is made for, to be kept with its G-code.
    func sliceSpools() -> [FileSpool] {
        let multi = activeMultiColourAssignments()
        if multi.count > 1 { return FileSpools.of(multi) }
        let support = activeSupportMaterial != nil
        let slots = activePrintSlots(filamentCount: support ? 2 : 1, supportsUseTool1: support)
        return FileSpools.of(slots, trays: reportedPrinterTrays())
    }

    /// The spools a G-code is to print from; empty when only the settings can say.
    func fileSpools(_ kept: [FileSpool], stats: GcodeStats) -> [FileSpool] {
        FileSpools.ofFile(kept, stats: stats, trays: reportedPrinterTrays(), slotsInGcode: spoolsAreInGcode)
    }

    /// The `slot_map` for a G-code.
    func filePrintSlots(_ kept: [FileSpool], stats: GcodeStats) -> [PrintSlot] {
        let spools = fileSpools(kept, stats: stats)
        if spools.isEmpty {
            return activePrintSlots(filamentCount: stats.filamentCount, supportsUseTool1: stats.supportsUseTool1)
        }
        return MultiColourMapping.toPrintSlots(FileSpools.assign(spools, stats: stats, trays: traysForFile()))
    }

    /// Klipper swaps spools by the commands in the G-code, so a finished file can't get other ones. The
    /// Snapmaker U1 is the exception: it is told at the start of the print, like the other brands.
    private var spoolsAreInGcode: Bool {
        guard let printer = selectedPrinter, printer.localProtocol == .moonraker else { return false }
        return !printer.model.localizedCaseInsensitiveContains("Snapmaker U1")
    }

    /// The spools a G-code can print from; none when it names its slots itself.
    private func traysForFile() -> [LoadedTray] { spoolsAreInGcode ? [] : reportedPrinterTrays() }

    /// True when the preview can offer other spools for a G-code.
    func canPickFileSpools() -> Bool {
        guard selectedPrinter != nil, !spoolsAreInGcode else { return false }
        let trays = reportedPrinterTrays()
        return trays.count > 1 || (trays.isEmpty && amsCapablePrinter())
    }

    /// The spools of a G-code to pick by hand; nil when there is nothing to pick.
    func openFileSpools(_ kept: [FileSpool], stats: GcodeStats) -> SpoolCheck? {
        let spools = fileSpools(kept, stats: stats)
        guard !spools.isEmpty, canPickFileSpools() else { return nil }
        let trays = reportedPrinterTrays()
        return SpoolCheck(rows: FileSpools.assign(spools, stats: stats, trays: trays), trays: trays, printing: false)
    }

    /// What to ask before a G-code prints; nil when the printer has the spools it was sliced for.
    func askForSpools(_ kept: [FileSpool], stats: GcodeStats) -> SpoolCheck? {
        let spools = fileSpools(kept, stats: stats)
        let trays = reportedPrinterTrays()
        guard FileSpools.changed(spools, stats: stats, trays: trays) else { return nil }
        let canPick = !spoolsAreInGcode
        // Nothing to pick: say which slots the G-code names instead of which spools would fit.
        let rows = FileSpools.assign(spools, stats: stats, trays: traysForFile())
        FirebaseTelemetry.logEvent("print_spools_changed", parameters: [
            "filaments": String(rows.filter(\.used).count), "trays": String(trays.count), "can_pick": String(canPick),
        ])
        return SpoolCheck(rows: rows, trays: trays, printing: true, canPick: canPick)
    }

    /// The native slice call this screen would start: the selected presets plus every override, exactly
    /// as `startSlice()` assembles them.
    var nativeSliceArguments: [String] {
        let printerName = config.printer ?? ""
        return [
            printerName,
            printSetupProcess() ?? "",
            config.filament ?? "",
            buildSliceOverridesIni(printerName: printerName),
        ]
    }

    /// `sliceFromSetup()` - commits the current Print setup choices and launches the real native
    /// slicer via `SliceEngine.sliceWithOverrides(...)`.
    @Published private(set) var lastSliceRequest: [String]?
    @Published private(set) var lastSliceOutputPath: String?

    func sliceFromSetup() {
        let process = printSetupProcess(tier: setupQuality)
        let selected = setupMaterial ?? printSetupMaterials.first
        if let selected {
            setupMaterial = selected
            mutate {
                $0.filament = selected.profile
                $0.filamentColor = selected.colorHex
                $0.filamentTrayId = selected.trayId
                $0.filamentCanvasId = selected.canvasId
                $0.process = process
            }
        }
        let args = nativeSliceArguments
        lastSliceRequest = args

        guard SliceEngine.isLoaded,
              let modelPath,
              let printerName = config.printer, !printerName.isEmpty,
              let filamentName = config.filament, !filamentName.isEmpty,
              let processName = process, !processName.isEmpty
        else { return }

        SliceEngine.setModelTransform(modelTransform)
        applyTextModifiersForSlice()
        if let mesh, let poses = partPoses,
           let rows = PartPlacement.poseRows(mesh, poses: poses, skipped: partsSkipped) {
            SliceEngine.setPartPoses(rows, rowCount: mesh.partsForRendering.count)
        } else {
            SliceEngine.setPartPoses([], rowCount: 0)
        }

        let outURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("slicepilot_out.gcode")
        let overrides = buildSliceOverridesIni(printerName: printerName)
        let plan = sliceFilamentPlan(primary: filamentName)
        if SliceEngine.sliceWithFilaments(
            modelPath: modelPath,
            addedModels: addedModels,
            fileFilaments: fileFilaments,
            printerName: printerName,
            filamentNames: plan.names,
            processName: processName,
            overridesIni: overrides,
            multiColour: plan.multiColour,
            outPath: outURL.path
        ) {
            lastSliceOutputPath = outURL.path
        }
    }

    // MARK: - Navigation (AppViewModel.kt:4502-4506)

    /// `leavePrintSetup()` - return to the home flow and release any model not held by an active print.
    @Published private(set) var leftPrintSetup = false

    func leavePrintSetup() {
        leftPrintSetup = true
        if !home.printJobHoldsModel() {
            home.discardModel()
        }
    }

    // MARK: - Shared string/asset helpers

    nonisolated static func normalizeProfileName(_ profile: String) -> String {
        profile.trimmingCharacters(in: .whitespaces).lowercased()
    }

    static func friendly(_ profile: String) -> String {
        MaterialOption.friendlyMaterial(profile)
    }

    static func nozzleDiameter(in profile: String) -> String? {
        SliceKit.nozzleDiameter(in: profile)
    }

    /// Parses the JSON string array returned by `SliceEngine.printers()` / `processes()` /
    /// `compatibleFilaments()` (the iOS counterpart of Android's `ui/NativeJson.kt`).
    /// While `SliceCore` is a stub it returns `"{}"`, which cleanly yields `[]`.
    static func stringArray(fromJSON json: String) -> [String] {
        guard let data = json.data(using: .utf8),
              let arr = try? JSONSerialization.jsonObject(with: data) as? [String]
        else { return [] }
        return arr
    }

    static func deduplicate(_ values: [String]) -> [String] {
        var seen = Set<String>()
        return values.filter { seen.insert($0).inserted }
    }
}

/// Serialises the native text work off the main thread: the surface copy (once per model) and each
/// stamp's wrapped preview build share one native surface, so they must not interleave
/// (`AppViewModel.rebuildTextStampMesh` + `textSurfaceMesh`).
private actor TextPreviewBuilder {
    private var surfaceGeneration = -1

    func build(
        stamp: TextStamp,
        surface: MeshData?,
        generation: Int,
        placement: SliceEngine.TextPlacement?
    ) -> SliceEngine.TextPreview? {
        SliceEngine.initializeBundledEngine()
        if generation != surfaceGeneration {
            // Copied once per loaded model, and only once text is actually used.
            SliceEngine.setTextSurface(surface)
            surfaceGeneration = generation
        }
        return SliceEngine.buildTextPreviewMesh(
            text: stamp.text,
            fontId: stamp.fontId,
            sizeMm: stamp.sizeMm,
            depthMm: stamp.depthMm,
            engrave: stamp.isEngrave,
            placement: placement
        )
    }

    func clearSurface() {
        SliceEngine.setTextSurface(nil)
        surfaceGeneration = -1
    }
}
