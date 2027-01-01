//
//  PrintSetupView.swift
//
//  Port of `android/app/src/main/java/world/yemyat/slicepilot/ui/PrintSetupScreen.kt` (1,893 lines).
//
//  Every card, section order, block-reason message, multi-part strip, parts checklist sheet,
//  AMS filament map, and fullscreen pose dock matches Android's `PrintSetupScreen.kt`.
//  Two platform pieces are explicitly bounded until their later phases land:
//    - 3D viewport (GLES `ModelPreviewView` on Android → Metal in Phase 6): when a mesh is loaded,
//      the card renders a plate-coloured placeholder carrying the real bounding-box maths rather
//      than faking a 3D mesh; with no mesh loaded (today's stub-core state) it renders the exact
//      empty/loading/error copy Android renders.
//    - Native slicing (`SliceCore` stub → Phase 2): tapping "Slice" commits the setup config and
//      records `vm.lastSliceRequest`.
//

import SliceKit
import SwiftUI
import UIKit

struct PrintMonitorJob: Identifiable {
    let id = UUID()
    let fileName: String
    let gcodePath: String
    let totalLayers: Int
    let estimatedSeconds: Int?
    let bedLeveling: Bool
    let timelapse: Bool
    let slots: [PrintSlot]
}

struct PrintSetupView: View {
    @ObservedObject var vm: PrintSetupViewModel
    let gcodeHistory: GcodeHistoryStore
    var onBack: (() -> Void)? = nil
    /// Goes to find another model for the plate.
    var onAddModel: () -> Void

    @Environment(\.appColorScheme) private var colors

    @State private var fullscreen = false
    @State private var initialPoseTool: FullscreenPoseTool = .scale
    @State private var showAdvanced = false
    @State private var showPartsSheet = false
    @State private var printMonitorJob: PrintMonitorJob?
    /// Opens once the slice screen is gone: opened any earlier, the print screen appears twice.
    @State private var nextPrintJob: PrintMonitorJob?
    @StateObject private var sliceFlow = SliceFlowViewModel()
    /// Print tapped on G-code sliced with no printer connected: open the connect sheet.
    @State private var showConnect = false
    /// The printer profile the current G-code was sliced for, so Print can catch a printer that
    /// slices with another profile (Android `slicedForProfile`).
    @State private var slicedForProfile: String?
    @State private var resliceNotice: String?
    /// Blocking text-fit problems found when Slice was tapped (`textFitGateOpen` on Android).
    @State private var textFitGateMessages: [String]?
    @State private var towerFit: SliceEngine.PrimeTowerFit?
    @State private var askDiscard = false
    /// The model files the system's save dialog is open for.
    @State private var savingModels: ModelFilesToSave?
    @State private var saveModelFailed = false

    private let plates = ["Textured", "Smooth"]
    private let qualities = ["Draft", "Standard", "Quality"]

    var body: some View {
        let materials = vm.printSetupMaterials
        let amsCapable = vm.amsCapablePrinter()
        let reportedTrays = vm.reportedPrinterTrays()
        let multiAssignments = vm.activeMultiColourAssignments()
        let multiColourActive = multiAssignments.count > 1
        let printerOptions = vm.setupPrinterOptions()
        let processOptions = vm.setupProcessOptions
        let process = vm.printSetupProcess(tier: vm.setupQuality, procs: processOptions)
        let volume = PrintSetupViewModel.printVolume(for: vm.config.printer ?? "")
            ?? PrintVolume(width: 256, depth: 256, height: 256)

        let meshData = vm.mesh
        let parts = meshData?.partsForRendering ?? []
        let placedPoses: [ModelTransform]? = {
            guard let poses = vm.partPoses, poses.count == parts.count, parts.count > 1 else { return nil }
            return poses
        }()
        let box: (width: Float, depth: Float, height: Float) = {
            guard let meshData else { return (0, 0, 0) }
            if let placedPoses {
                let included = parts.indices.map { !vm.partsSkipped.contains($0) }
                let footprint = PartPlacement.unionFootprint(parts, placedPoses, included: included)
                let height = PartPlacement.printedHeightMm(parts, placedPoses, skipped: vm.partsSkipped)
                return (footprint.width, footprint.depth, height)
            }
            let halfX = (meshData.maxX - meshData.minX) / 2
            let halfY = (meshData.maxY - meshData.minY) / 2
            let halfZ = (meshData.maxZ - meshData.minZ) / 2
            let ext = vm.modelTransform.extents(halfX, halfY, halfZ)
            return (ext[0] * 2, ext[1] * 2, ext[2] * 2)
        }()
        let fits = box.width <= volume.width && box.depth <= volume.depth && box.height <= volume.height

        let blockReason: String? = {
            if vm.modelFileName == nil { return String(localized: "Pick a model to slice") }
            if vm.modelError != nil { return String(localized: "That file couldn't be opened") }
            if vm.modelLoading || vm.addingModel != nil { return String(localized: "Still reading the model…") }
            // No printer connected is fine: slice on the chosen profile, save the G-code, and
            // connect when it is time to print (Android "Just slice it").
            if vm.selectedPrinter == nil && (vm.config.printer ?? "").isEmpty { return String(localized: "Pick the printer to slice for") }
            if !multiColourActive && vm.setupMaterial == nil { return String(localized: "Pick the material to print with") }
            if parts.count > 1 && vm.partsSkipped.count >= parts.count { return String(localized: "Select at least one part to print") }
            if !fits { return String(localized: "Model is larger than the build volume") }
            return nil
        }()

        GeometryReader { proxy in
            let width = proxy.size.width
            let isTwoPane = AdaptiveLayout.useTwoPane(for: width)
            let widthClass = AdaptiveLayout.widthClass(for: width)
            let spec = AdaptiveLayout.feedSpec(for: width)
            let previewHeight: CGFloat = isTwoPane
                ? max(320, min(500, proxy.size.height - 220))
                : (widthClass == .medium ? 320 : 240)

            VStack(spacing: 0) {
                headerRow
                    .frame(maxWidth: isTwoPane ? spec.maxContentWidth : AdaptiveLayout.mediumSingleColumnMaxWidth)
                    .frame(maxWidth: .infinity)

                if isTwoPane {
                    HStack(alignment: .top, spacing: Space.lg) {
                        ScrollView {
                            modelCard(
                                meshData: meshData,
                                parts: parts,
                                box: box,
                                volume: volume,
                                fits: fits,
                                extruderColors: vm.previewExtruderColors(multiAssignments: multiAssignments),
                                previewHeight: previewHeight
                            )
                            .padding(.vertical, Space.md)
                        }
                        .frame(maxWidth: .infinity)

                        VStack(spacing: 0) {
                            ScrollView {
                                VStack(alignment: .leading, spacing: Space.md) {
                                    configurationCard(
                                        materials: materials,
                                        amsCapable: amsCapable,
                                        reportedTrays: reportedTrays,
                                        multiAssignments: multiAssignments,
                                        multiColourActive: multiColourActive,
                                        printerOptions: printerOptions,
                                        processOptions: processOptions,
                                        process: process
                                    )

                                    SwitchRow(
                                        icon: "wrench.and.screwdriver.fill",
                                        title: String(localized: "Supports"),
                                        subtitle: supportsSubtitle(vm.config),
                                        checked: vm.config.supportEnabled,
                                        onCheckedChange: { enabled in
                                            Task { @MainActor in vm.setSupportEnabled(enabled) }
                                        }
                                    )

                                    if vm.printerVM.timelapseCapabilities.canRecord {
                                        SwitchRow(
                                            icon: "video.fill",
                                            title: String(localized: "Time-lapse"),
                                            subtitle: vm.printerVM.timelapseRecording
                                                ? String(localized: "Record a time-lapse video on the printer")
                                                : String(localized: "Off · no time-lapse recorded"),
                                            checked: vm.printerVM.timelapseRecording,
                                            onCheckedChange: { enabled in
                                                Task { @MainActor in vm.printerVM.timelapseRecording = enabled }
                                            }
                                        )
                                    }

                                    SettingsRow(
                                        icon: "slider.horizontal.3",
                                        title: String(localized: "Advanced settings"),
                                        subtitle: advancedSummary(vm.config),
                                        onClick: { showAdvanced = true }
                                    )

                                    Spacer().frame(height: Space.xs)
                                }
                                .padding(.vertical, Space.md)
                            }

                            bottomSliceBar(blockReason: blockReason, constrainWidth: false)
                        }
                        .frame(maxWidth: .infinity)
                    }
                    .padding(.horizontal, spec.horizontalPadding)
                    .frame(maxWidth: spec.maxContentWidth, maxHeight: .infinity)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        VStack(alignment: .leading, spacing: Space.md) {
                            modelCard(
                                meshData: meshData,
                                parts: parts,
                                box: box,
                                volume: volume,
                                fits: fits,
                                extruderColors: vm.previewExtruderColors(multiAssignments: multiAssignments),
                                previewHeight: previewHeight
                            )

                            configurationCard(
                                materials: materials,
                                amsCapable: amsCapable,
                                reportedTrays: reportedTrays,
                                multiAssignments: multiAssignments,
                                multiColourActive: multiColourActive,
                                printerOptions: printerOptions,
                                processOptions: processOptions,
                                process: process
                            )

                            SwitchRow(
                                icon: "wrench.and.screwdriver.fill",
                                title: String(localized: "Supports"),
                                subtitle: supportsSubtitle(vm.config),
                                checked: vm.config.supportEnabled,
                                onCheckedChange: { enabled in
                                    Task { @MainActor in vm.setSupportEnabled(enabled) }
                                }
                            )

                            if vm.printerVM.timelapseCapabilities.canRecord {
                                SwitchRow(
                                    icon: "video.fill",
                                    title: String(localized: "Time-lapse"),
                                    subtitle: vm.printerVM.timelapseRecording
                                        ? String(localized: "Record a time-lapse video on the printer")
                                        : String(localized: "Off · no time-lapse recorded"),
                                    checked: vm.printerVM.timelapseRecording,
                                    onCheckedChange: { enabled in
                                        Task { @MainActor in vm.printerVM.timelapseRecording = enabled }
                                    }
                                )
                            }

                            SettingsRow(
                                icon: "slider.horizontal.3",
                                title: String(localized: "Advanced settings"),
                                subtitle: advancedSummary(vm.config),
                                onClick: { showAdvanced = true }
                            )

                            Spacer().frame(height: Space.xs)
                        }
                        .padding(.horizontal, spec.horizontalPadding)
                        .padding(.vertical, Space.md)
                        .frame(maxWidth: AdaptiveLayout.mediumSingleColumnMaxWidth)
                        .frame(maxWidth: .infinity)
                    }

                    bottomSliceBar(blockReason: blockReason, constrainWidth: widthClass != .compact)
                }
            }
            .background(colors.background)
        }
        .onAppear { ensureDefaultMaterial(materials: materials) }
        .onChange(of: materials) { _, next in ensureDefaultMaterial(materials: next) }
        .onChange(of: vm.sliceOnScreen) { _, open in
            if !open, case .slicing = sliceFlow.phase { sliceFlow.cancelSlice() }
        }
        .sheet(isPresented: $showAdvanced) {
            AdvancedSettingsSheet(vm: vm, onDismiss: { showAdvanced = false })
        }
        .sheet(isPresented: $showPartsSheet) {
            if parts.count > 1 {
                PartsSheet(
                    parts: parts,
                    poses: vm.partPoses,
                    selectedIndex: min(max(vm.selectedPart, 0), parts.count - 1),
                    skipped: vm.partsSkipped,
                    onTogglePrint: { idx in vm.setPartPrinted(idx, vm.partsSkipped.contains(idx), plateW: volume.width, plateH: volume.depth) },
                    onSelectAll: { vm.setAllPartsPrinted(true, plateW: volume.width, plateH: volume.depth) },
                    onSelectNone: { vm.setAllPartsPrinted(false, plateW: volume.width, plateH: volume.depth) },
                    onArrange: { vm.arrangeParts(plateW: volume.width, plateH: volume.depth) },
                    onPosePart: { idx in
                        vm.selectPart(idx)
                        showPartsSheet = false
                        fullscreen = true
                    },
                    onDismiss: { showPartsSheet = false }
                )
            }
        }
        .fullScreenCover(isPresented: $fullscreen) {
            PrintSetupPoseSheet(
                vm: vm,
                volume: volume,
                initialTool: initialPoseTool,
                extruderColors: vm.previewExtruderColors(multiAssignments: multiAssignments),
                onClose: { fullscreen = false }
            )
        }
        .fullScreenCover(isPresented: $vm.sliceOnScreen, onDismiss: {
            printMonitorJob = nextPrintJob
            nextPrintJob = nil
        }) {
            SliceFlowView(
                vm: sliceFlow,
                setup: vm,
                gcodeHistory: gcodeHistory,
                onClose: { vm.sliceOnScreen = false },
                canPrint: { canPrintSlice() },
                onStartPrint: { gcodePath, stats, slots in
                    let job = PrintMonitorJob(
                        fileName: URL(fileURLWithPath: gcodePath).lastPathComponent,
                        gcodePath: gcodePath,
                        totalLayers: max(1, stats.layerCount ?? 1),
                        estimatedSeconds: stats.estimatedSeconds,
                        bedLeveling: sliceFlow.bedLeveling,
                        timelapse: vm.printerVM.timelapseRecording,
                        slots: slots
                    )
                    vm.recordNextPlateForActivePrint()
                    nextPrintJob = job
                    vm.sliceOnScreen = false
                }
            )
        }
        .sheet(item: $savingModels) { models in
            ModelFileSaver(urls: models.urls) {
                FirebaseTelemetry.logEvent("model_file_saved", parameters: ["models": String(models.urls.count), "platform": "ios"])
            }
            .ignoresSafeArea()
        }
        .alert("Couldn't save the model file", isPresented: $saveModelFailed) {
            Button("OK", role: .cancel) {}
        }
        .sheet(isPresented: $showConnect) {
            ConnectSheet(home: vm.home, onDismiss: { showConnect = false })
        }
        .alert(
            "Slice again",
            isPresented: Binding(get: { resliceNotice != nil }, set: { if !$0 { resliceNotice = nil } })
        ) {
            Button("OK", role: .cancel) { resliceNotice = nil }
        } message: {
            Text(resliceNotice ?? "")
        }
        .alert(
            "Text won't print as shown",
            isPresented: Binding(get: { textFitGateMessages != nil }, set: { if !$0 { textFitGateMessages = nil } })
        ) {
            Button("Fix text") {
                textFitGateMessages = nil
                initialPoseTool = .text
                // Let the alert finish dismissing before presenting the editor.
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(350))
                    fullscreen = true
                }
            }
            Button("Slice anyway", role: .cancel) {
                textFitGateMessages = nil
                startLiveSlice()
            }
        } message: {
            Text((textFitGateMessages ?? []).joined(separator: "\n\n"))
        }
        .fullScreenCover(item: $printMonitorJob) { job in
            PrintMonitorView(
                printerVM: vm.printerVM,
                gcodeFileName: job.fileName,
                gcodePath: job.gcodePath,
                totalLayers: job.totalLayers,
                estimatedSeconds: job.estimatedSeconds,
                bedLeveling: job.bedLeveling,
                timelapse: job.timelapse,
                slots: job.slots,
                nextPlate: vm.nextPlateAfterPrint,
                onNextPlate: {
                    printMonitorJob = nil
                    vm.openNextPlateAfterPrint()
                },
                onBack: { printMonitorJob = nil },
                onDone: {
                    printMonitorJob = nil
                    onBack?()
                }
            )
        }
    }

    // MARK: - Header (`PrintSetupScreen.kt:260`)

    private var headerRow: some View {
        HStack(spacing: Space.sm) {
            if let onBack {
                Button {
                    // One model is quickly opened again, several take a while to find and lay out.
                    if vm.plateFiles.count > 1 {
                        askDiscard = true
                    } else {
                        vm.leavePrintSetup()
                        onBack()
                    }
                } label: {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(colors.onBackground)
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Back")
                .alert("Discard these models?", isPresented: $askDiscard) {
                    Button("Discard", role: .destructive) {
                        vm.leavePrintSetup()
                        onBack()
                    }
                    Button("Keep editing", role: .cancel) {}
                } message: {
                    Text("You'd have to pick the files again to print them.")
                }
            }

            Text("Print setup")
                .font(.system(size: 26, weight: .bold))
                .foregroundStyle(colors.onBackground)

            Spacer()
        }
        .padding(.horizontal, Space.lg)
        .padding(.top, Space.sm)
        .padding(.bottom, Space.xs)
    }

    // MARK: - Bottom pinned Slice bar (`PrintSetupScreen.kt:272`)

    private func bottomSliceBar(blockReason: String?, constrainWidth: Bool) -> some View {
        let fitKey = [
            vm.mesh.map { "\($0.minX),\($0.minY),\($0.minZ),\($0.maxX),\($0.maxY),\($0.maxZ)" } ?? "",
            "\(vm.modelTransform.rotX),\(vm.modelTransform.rotY),\(vm.modelTransform.rotZ),\(vm.modelTransform.scaleX),\(vm.modelTransform.scaleY),\(vm.modelTransform.scaleZ),\(vm.modelTransform.offsetX),\(vm.modelTransform.offsetY)",
            "\(vm.partPoses.hashValue),\(vm.partsSkipped.hashValue)",
            vm.config.printer ?? "",
            vm.setupProcess ?? "",
            vm.setupQuality,
            vm.setupMaterial?.key ?? "",
            "\(vm.multiColourEnabled)",
            "\(vm.config.layerHeight ?? -1)",
            "\(vm.config.flushMultiplier ?? -1)",
            "\(vm.config.flushPairs.hashValue)",
            "\(vm.activeMultiColourAssignments().count)",
            vm.activeSupportMaterial?.key ?? "",
        ].joined(separator: "|")

        return VStack(alignment: .leading, spacing: Space.xs) {
            if let fit = towerFit {
                if fit.status == .noRoom {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 15))
                            .foregroundStyle(Color.orange)
                        Text("Prime tower (~\(Int(fit.towerW.rounded()))×\(Int(fit.towerD.rounded())) mm) may not fit next to this model. Scale or move it, or print with fewer colours.")
                            .font(.system(size: 12))
                            .foregroundStyle(colors.onSurface)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.orange.opacity(0.12), in: RoundedRectangle(cornerRadius: 10))
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(Color.orange.opacity(0.45), lineWidth: 1))
                } else if fit.status == .willShift {
                    let shiftMm = Int(hypot(Double(fit.shiftDx), Double(fit.shiftDy)).rounded())
                    HStack(spacing: 6) {
                        Image(systemName: "info.circle")
                            .font(.system(size: 12))
                            .foregroundStyle(colors.onSurfaceVariant)
                        Text("Model will auto-shift ~\(shiftMm) mm to fit the prime tower.")
                            .font(.system(size: 12))
                            .foregroundStyle(colors.onSurfaceVariant)
                    }
                    .padding(.leading, 2)
                }
            }
            if let blockReason {
                Text(blockReason)
                    .font(.system(size: 12))
                    .foregroundStyle(colors.onSurfaceVariant)
                    .padding(.leading, 2)
            }
            BrandButton(
                text: String(localized: "Slice"),
                onClick: {
                    // Text problems that would visibly ruin the print are asked about first,
                    // because the Text panel's warnings are easy to miss once it is closed.
                    let blocking = vm.blockingTextWarnings()
                    if blocking.isEmpty {
                        startLiveSlice()
                    } else {
                        textFitGateMessages = blocking
                    }
                },
                role: .Primary,
                enabled: blockReason == nil,
                icon: "scissors",
                height: ButtonSize.Large,
                fullWidth: true
            )
        }
        .task(id: fitKey) {
            towerFit = await vm.checkPrimeTowerFit()
        }
        .padding(.horizontal, Space.lg)
        .padding(.vertical, Space.sm)
        .frame(maxWidth: constrainWidth ? AdaptiveLayout.mediumSingleColumnMaxWidth : .infinity)
        .frame(maxWidth: .infinity)
        .background(colors.surface)
        .overlay(alignment: .top) {
            Rectangle()
                .fill(Color.LanternGold.opacity(0.18))
                .frame(height: 1)
        }
    }

    // MARK: - Colour hints (which colours each piece / plate prints in)

    /// Filament indices each model plate uses (empty when the mesh carries no per-triangle extruders).
    private func plateFilaments(_ partFilaments: [[Int]]?) -> [[Int]] {
        guard let partFilaments else { return [] }
        return vm.modelPlates.map { plate in
            Array(Set(plate.partIndices.flatMap { $0 < partFilaments.count ? partFilaments[$0] : [] })).sorted()
        }
    }

    /// The spool colours the given filament indices will print with; empty when not multi-colour.
    private func spoolHexes(_ indices: [Int], _ assignments: [ResolvedFilamentAssignment]) -> [String] {
        guard assignments.count > 1 else { return [] }
        return indices.compactMap { $0 < assignments.count ? assignments[$0].spoolColorHex : nil }
    }

    /// Saves the models on the plate as the files they came from: moves, scaling and text made in the app
    /// are not in them.
    private func saveModelFiles() {
        do {
            savingModels = ModelFilesToSave(urls: try modelFilesToSave())
        } catch {
            FirebaseTelemetry.recordError("model_file_save_failed", message: error.localizedDescription, properties: ["platform": "ios"])
            saveModelFailed = true
        }
    }

    /// The files on the plate. They all go to one folder, so the second "cube.stl" is saved as "cube 2.stl".
    private func modelFilesToSave() throws -> [URL] {
        let fm = FileManager.default
        var names = Set<String>()
        return try vm.plateFiles.map { file in
            let url = URL(fileURLWithPath: file.path)
            guard fm.fileExists(atPath: file.path) else { throw CocoaError(.fileNoSuchFile) }
            if names.insert(url.lastPathComponent.lowercased()).inserted { return url }
            var number = 2
            while !names.insert("\(file.title) \(number).\(url.pathExtension)".lowercased()).inserted { number += 1 }
            let folder = fm.temporaryDirectory.appendingPathComponent("saving", isDirectory: true)
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let copy = folder.appendingPathComponent("\(file.title) \(number).\(url.pathExtension)")
            try? fm.removeItem(at: copy)
            try fm.copyItem(at: url, to: copy)
            return copy
        }
    }

    // MARK: - Card 1: Model & build plate (`PrintSetupScreen.kt:318`)

    private func modelCard(
        meshData: MeshData?,
        parts: [MeshPart],
        box: (width: Float, depth: Float, height: Float),
        volume: PrintVolume,
        fits: Bool,
        extruderColors: [String],
        previewHeight: CGFloat = 240
    ) -> some View {
        let printerSubtitle: String = {
            if let p = vm.selectedPrinter {
                let localTag = p.isLocal ? " (\(String(localized: "Local")))" : ""
                let displayName = p.name.isEmpty ? p.model : p.name
                return "\(displayName) · \(p.model)\(localTag) · \(vm.selectedNozzle) mm"
            }
            if let profile = vm.config.printer, !profile.isEmpty {
                let shortName = profile.components(separatedBy: " 0.").first ?? profile
                return String(localized: "\(shortName) · not connected")
            }
            return String(localized: "No printer selected · \(vm.selectedNozzle) mm")
        }()

        return BrandCard {
            VStack(alignment: .leading, spacing: Space.sm) {
                HStack(alignment: .center, spacing: Space.sm) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(
                            vm.plateFiles.count > 1
                                ? String(localized: "\(vm.plateFiles.count) models")
                                : vm.modelFileName ?? String(localized: "No model")
                        )
                            .styled(Typography.titleMedium)
                            .foregroundStyle(colors.onSurface)
                            .lineLimit(1)
                        Text(printerSubtitle)
                            .styled(Typography.bodySmall)
                            .foregroundStyle(colors.onSurfaceVariant)
                            .lineLimit(2)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)

                    if meshData != nil && !fullscreen {
                        Button(action: saveModelFiles) {
                            Image(systemName: "arrow.down.to.line")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(colors.onSecondaryContainer)
                                .frame(width: 30, height: 30)
                                .background(colors.secondaryContainer, in: Circle())
                                .overlay(Circle().strokeBorder(Color.LanternGold.opacity(0.35), lineWidth: 1))
                                .padding(.vertical, 7)
                                .padding(.leading, 7)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Save model file")

                        Button {
                            initialPoseTool = .scale
                            fullscreen = true
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "cube.transparent")
                                    .font(.system(size: 12, weight: .semibold))
                                Text("Edit 3D")
                                    .font(.system(size: 12, weight: .semibold))
                            }
                            .foregroundStyle(colors.onSecondaryContainer)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 7)
                            .background(colors.secondaryContainer, in: Capsule())
                            .overlay(Capsule().strokeBorder(Color.LanternGold.opacity(0.35), lineWidth: 1))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Edit 3D model transform")
                    }
                }

                if vm.modelFileName == nil {
                    Text("No file selected yet — pick one from Home or the Files tab.")
                        .styled(Typography.bodySmall)
                        .foregroundStyle(colors.onSurfaceVariant)
                } else if let loadErr = vm.modelError {
                    Text("That file couldn't be opened · \(loadErr.code) \(loadErr.message)")
                        .styled(Typography.bodySmall)
                        .foregroundStyle(colors.error)
                } else if meshData == nil && vm.modelLoading {
                    HStack(spacing: Space.sm) {
                        ProgressView()
                            .controlSize(.small)
                            .tint(colors.primary)
                        Text(vm.modelLoadProgress.map { String(localized: "Reading model… \($0)%") } ?? String(localized: "Reading model…"))
                            .font(.system(size: 13))
                            .foregroundStyle(colors.onSurfaceVariant)
                    }
                } else if let mesh = meshData, !fullscreen {
                    let activePoses: [ModelTransform] = {
                        if let pp = vm.partPoses, pp.count == parts.count, parts.count > 1 { return pp }
                        return [vm.modelTransform]
                    }()
                    ZStack(alignment: .bottomLeading) {
                        ModelPreview3DView(
                            mesh: mesh,
                            volume: volume,
                            poses: activePoses,
                            skipped: vm.partsSkipped,
                            selectedPart: vm.selectedPart,
                            plateColorHex: vm.plateColorHex(for: vm.setupPlate),
                            modelColorHex: vm.config.filamentColor ?? "#D94F3D",
                            extruderColors: extruderColors,
                            darkBackground: colors.background == .NightBackground,
                            textOverlays: vm.textOverlays(mesh: mesh, poses: activePoses, volume: volume)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: Radius.md, style: .circular))

                        Text(verbatim: "\(Int(box.width))×\(Int(box.depth))×\(Int(box.height)) mm")
                            .font(.system(size: 12, weight: .semibold).monospacedDigit())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(.black.opacity(0.55), in: Capsule())
                            .padding(10)
                    }
                    .frame(maxWidth: .infinity)
                    .frame(height: previewHeight)

                    // Quick 3D transform strip (Android v1.12.1 parity)
                    quickTransformStrip(parts: parts)
                    copiesRow(parts: parts, volume: volume)
                    modelsRow(parts: parts)
                }

                if meshData != nil, !fits {
                    WarningBanner(
                        title: String(localized: "Model is larger than the build volume"),
                        detail: String(localized: "Model \(Int(box.width))×\(Int(box.depth))×\(Int(box.height)) mm · Max \(Int(volume.width))×\(Int(volume.depth))×\(Int(volume.height)) mm"),
                        actionLabel: String(localized: "Fit to plate"),
                        onAction: { vm.fitModelToPlate(volume) }
                    )
                }

                let multiForHints = vm.activeMultiColourAssignments()
                let partFilaments = meshData?.filamentsPerPart()
                if vm.modelPlates.count > 1 {
                    InlinePlatePickerStrip(
                        plates: vm.modelPlates,
                        plateColours: plateFilaments(partFilaments).map { spoolHexes($0, multiForHints) },
                        selectedPlateIndex: vm.selectedPlateIndex,
                        onSelectPlate: { idx in
                            vm.selectModelPlate(idx, plateW: volume.width, plateH: volume.depth)
                        }
                    )
                }

                let partNames = meshData?.parts.map(\.name) ?? []
                if partNames.count > 1 {
                    InlinePartsStrip(
                        names: partNames,
                        partColours: (partFilaments ?? []).map { spoolHexes($0, multiForHints) },
                        selectedIndex: min(max(vm.selectedPart, 0), partNames.count - 1),
                        skipped: vm.partsSkipped,
                        onSelect: { vm.selectPart($0) },
                        onTogglePrint: { idx in vm.setPartPrinted(idx, vm.partsSkipped.contains(idx), plateW: volume.width, plateH: volume.depth) },
                        onArrange: { vm.arrangeParts(plateW: volume.width, plateH: volume.depth) },
                        onPose: { fullscreen = true },
                        onManage: { showPartsSheet = true }
                    )
                    let choices = vm.partColourChoices()
                    if !choices.isEmpty, !vm.modelLoading {
                        let part = min(max(vm.selectedPart, 0), partNames.count - 1)
                        PartColourRow(
                            choices: choices,
                            selected: vm.partSpool(part, multiForHints),
                            // The way back for a part that comes in several colours, or in another one.
                            canReset: !multiForHints.isEmpty && meshData?.parts[part].filament != nil,
                            onSelect: { vm.setPartColour(part, spool: $0) },
                            onReset: { vm.setPartColour(part, spool: nil) }
                        )
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: - Card 2: Print configuration (`PrintSetupScreen.kt:425`)

    private func configurationCard(
        materials: [MaterialOption],
        amsCapable: Bool,
        reportedTrays: [LoadedTray],
        multiAssignments: [ResolvedFilamentAssignment],
        multiColourActive: Bool,
        printerOptions: [String],
        processOptions: [String],
        process: String?
    ) -> some View {
        let isMultiColourModel = vm.modelFilamentInfo?.isMultiColour == true

        return BrandCard {
            VStack(alignment: .leading, spacing: Space.md) {
                if isMultiColourModel && amsCapable {
                    // Only Bambu Lab calls its spool changer AMS.
                    let isBambu = (vm.config.printer ?? "").hasPrefix("Bambu Lab")
                    VStack(alignment: .leading, spacing: Space.xs) {
                        BrandSectionLabel(text: String(localized: "Colour mode"))
                        SegmentedControl(
                            options: [isBambu ? String(localized: "Multi-colour (AMS)") : String(localized: "Multi-colour"), String(localized: "Single colour")],
                            selectedIndex: vm.multiColourEnabled ? 0 : 1,
                            onSelect: { vm.setMultiColourEnabled($0 == 0) }
                        )
                    }
                } else if isMultiColourModel && !amsCapable {
                    let count = vm.modelFilamentInfo?.usedFilaments.count ?? 2
                    WarningBanner(
                        title: String(localized: "Single-colour printer"),
                        detail: String(localized: "This 3MF uses \(count) colours, but this printer has no AMS/Canvas — it will slice in one colour.")
                    )
                }

                if multiColourActive {
                    let plateFils = plateFilaments(vm.mesh?.filamentsPerPart())
                    AmsFilamentMapSection(
                        assignments: multiAssignments,
                        plateNamesByFilament: {
                            guard vm.modelPlates.count > 1 else { return [:] }
                            var out: [Int: [String]] = [:]
                            for (pi, idxs) in plateFils.enumerated() where pi < vm.modelPlates.count {
                                for i in idxs { out[i, default: []].append(vm.modelPlates[pi].name) }
                            }
                            return out
                        }(),
                        currentPlate: {
                            guard vm.modelPlates.count > 1, !plateFils.isEmpty,
                                  let pi = vm.selectedPlateIndex, pi < vm.modelPlates.count, pi < plateFils.count
                            else { return nil }
                            return (vm.modelPlates[pi].name, Set(plateFils[pi]))
                        }(),
                        reportedTrays: reportedTrays,
                        hasCustomMapping: !vm.amsSlotOverrides.isEmpty,
                        isLocalWithoutTrays: vm.selectedPrinter?.isLocal == true && reportedTrays.isEmpty,
                        onSelectSlot: { idx, slot in vm.setAmsSlotForModelFilament(idx, slot: slot) },
                        profileOptionsFor: { vm.setupFilamentProfileOptions(spoolType: $0) },
                        onSelectProfile: { tray, profile in
                            vm.setSpoolProfile(
                                trayId: tray.trayId,
                                canvasId: tray.canvasId,
                                spoolType: tray.type.isEmpty ? tray.name : tray.type,
                                profile: profile
                            )
                        },
                        onAutoMatch: { vm.autoMatchAmsSlots() },
                        onEnterAccessCode: { vm.requestAccessCodeEntry() }
                    )
                } else {
                    DropdownRow(
                        label: String(localized: "Material"),
                        options: materials.map { MenuOption(label: $0.label, value: $0, swatch: filamentColor($0.colorHex)) },
                        selected: materials.first { $0.key == vm.setupMaterial?.key },
                        onSelect: { vm.setSetupMaterial($0) }
                    )

                    // A reported spool only says its type ("PETG"), so the preset sliced with is a
                    // guess; let the user name the real one (Rapid PETG, PETG HF, ...).
                    if let spool = materials.first(where: { $0.key == vm.setupMaterial?.key }),
                       let spoolType = spool.spoolType {
                        let profiles = vm.setupFilamentProfileOptions(spoolType: spoolType)
                        if profiles.count > 1 {
                            DropdownRow(
                                label: String(localized: "Filament profile"),
                                options: profiles.map { MenuOption(label: MaterialOption.friendlyMaterial($0), value: $0) },
                                selected: spool.profile,
                                onSelect: { vm.setSpoolProfile(trayId: spool.trayId, canvasId: spool.canvasId, spoolType: spoolType, profile: $0) }
                            )
                        }
                    }

                    // Klipper and Creality printers have no access code and no slots to pick by hand.
                    let handPicked = ![.moonraker, .crealityWs].contains(vm.selectedPrinter?.localProtocol)
                    if vm.selectedPrinter?.isLocal == true && handPicked && vm.lanSpools().isEmpty {
                        VStack(alignment: .leading, spacing: Space.xs) {
                            BrandSectionLabel(text: String(localized: "Printer spool"))
                            HStack(spacing: Space.xs) {
                                ForEach(0..<4, id: \.self) { trayId in
                                    let selected = (vm.config.filamentTrayId ?? 0) == trayId
                                    Button {
                                        vm.setPrintSlot(canvasId: 0, trayId: trayId)
                                    } label: {
                                        Text("Slot \(trayId + 1)")
                                            .font(.system(size: 13, weight: selected ? .semibold : .medium))
                                            .foregroundStyle(selected ? colors.onSecondaryContainer : colors.onSurface)
                                            .padding(.horizontal, 12)
                                            .padding(.vertical, 7)
                                            .background(
                                                selected ? colors.secondaryContainer : colors.surfaceVariant.opacity(0.5),
                                                in: RoundedRectangle(cornerRadius: 10, style: .circular)
                                            )
                                            .overlay(
                                                RoundedRectangle(cornerRadius: 10, style: .circular)
                                                    .strokeBorder(
                                                        selected ? Color.LanternGold : Color.LanternGold.opacity(0.2),
                                                        lineWidth: 1
                                                    )
                                            )
                                    }
                                    .buttonStyle(.plain)
                                }
                            }
                            Text("The printer didn't report its loaded filament — pick the slot it should load from.")
                                .font(.system(size: 12))
                                .foregroundStyle(colors.onSurfaceVariant)
                            Button("Enter the printer's access code to load its filament") {
                                vm.requestAccessCodeEntry()
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(colors.primary)
                        }
                    }
                }

                VStack(alignment: .leading, spacing: Space.xs) {
                    BrandSectionLabel(text: String(localized: "Build plate"))
                    SegmentedControl(
                        options: plates.map(plateTypeLabel),
                        selectedIndex: max(0, plates.firstIndex(of: vm.setupPlate) ?? 0),
                        onSelect: { vm.setSetupPlate(plates[$0]) }
                    )
                }

                VStack(alignment: .leading, spacing: Space.xs) {
                    BrandSectionLabel(text: String(localized: "Quality"))
                    SegmentedControl(
                        options: qualities.map(qualityTierLabel),
                        selectedIndex: max(0, qualities.firstIndex(of: vm.setupQuality) ?? 1),
                        onSelect: { vm.setSetupQuality(qualities[$0]) }
                    )
                }

                if !printerOptions.isEmpty || !vm.allPrinterProfiles.isEmpty {
                    PrinterProfileSelectorRow(
                        setup: vm,
                        label: String(localized: "Printer"),
                        selected: vm.config.printer,
                        recommended: printerOptions,
                        allProfiles: vm.allPrinterProfiles.isEmpty ? printerOptions : vm.allPrinterProfiles,
                        enabled: true,
                        onSelect: { vm.setSetupPrinter($0) }
                    )
                }

                if !processOptions.isEmpty {
                    DropdownRow(
                        label: String(localized: "Process"),
                        options: processOptions.map { MenuOption(label: $0, value: $0) },
                        selected: process,
                        onSelect: { vm.setSetupProcess($0) }
                    )
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func quickTransformStrip(parts: [MeshPart]) -> some View {
        let activePose: ModelTransform = {
            if let pp = vm.partPoses, pp.count == parts.count, parts.count > 1, pp.indices.contains(vm.selectedPart) {
                return pp[vm.selectedPart]
            }
            return vm.modelTransform
        }()
        let textCount = vm.textStamps.count
        let items: [(FullscreenPoseTool, String, String, Bool)] = [
            (.text, textCount > 0 ? "\(FullscreenPoseTool.text.label) · \(textCount)" : FullscreenPoseTool.text.label, "textformat", textCount > 0),
            (.scale, activePose.isScaled ? "\(FullscreenPoseTool.scale.label) · \(activePose.scalePercentLabel)" : FullscreenPoseTool.scale.label, "arrow.up.left.and.arrow.down.right", activePose.isScaled),
            (.rotate, FullscreenPoseTool.rotate.label, "rotate.right", activePose.rotX != 0 || activePose.rotY != 0 || activePose.rotZ != 0),
            (.mirror, FullscreenPoseTool.mirror.label, "arrow.left.and.right.righttriangle.left.righttriangle.right", activePose.mirrorX || activePose.mirrorY || activePose.mirrorZ),
            (.move, FullscreenPoseTool.move.label, "arrow.up.and.down.and.arrow.left.and.right", abs(activePose.offsetX) > 0.1 || abs(activePose.offsetY) > 0.1),
            (.face, FullscreenPoseTool.face.label, "square.on.square", false),
        ]
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 5) {
                ForEach(items, id: \.0) { tool, label, icon, active in
                    Button {
                        initialPoseTool = tool
                        fullscreen = true
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: icon)
                                .font(.system(size: 11, weight: .semibold))
                            Text(label)
                                .font(.system(size: 11.5, weight: active ? .bold : .medium))
                                .lineLimit(1)
                                .fixedSize()
                        }
                        .foregroundStyle(active ? colors.onSecondaryContainer : colors.onSurface)
                        .padding(.horizontal, 8.5)
                        .padding(.vertical, 6)
                        .background(
                            active ? colors.secondaryContainer : colors.surfaceVariant.opacity(0.55),
                            in: Capsule()
                        )
                        .overlay(
                            Capsule().strokeBorder(
                                active ? Color.LanternGold : Color.LanternGold.opacity(0.22),
                                lineWidth: 1
                            )
                        )
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    @ViewBuilder
    private func copiesRow(parts: [MeshPart], volume: PrintVolume) -> some View {
        if !parts.isEmpty {
            let copied = min(max(vm.selectedPart, 0), parts.count - 1)
            let copies = PartCopies.family(of: copied, in: parts)
            CopiesRow(
                count: copies.count,
                partName: parts.filter { $0.copyOf == nil }.count > 1
                    ? parts[PartCopies.source(of: copied, in: parts)].name
                    : nil,
                canAdd: !vm.partsSkipped.contains(copied),
                onAdd: { vm.duplicatePart(copied, plateW: volume.width, plateH: volume.depth) },
                onRemove: {
                    let copy = parts[copied].copyOf != nil ? copied : copies.last ?? copied
                    vm.removeCopy(copy, plateW: volume.width, plateH: volume.depth)
                }
            )
        }
    }

    @ViewBuilder
    private func modelsRow(parts: [MeshPart]) -> some View {
        if !parts.isEmpty {
            let files = vm.plateFiles
            ModelsRow(
                names: files.map(\.title),
                selectedIndex: parts[min(max(vm.selectedPart, 0), parts.count - 1)].file,
                adding: vm.addingModel,
                onSelect: { file in
                    let own = parts.indices.filter { parts[$0].file == file }
                    if let part = own.first(where: { !vm.partsSkipped.contains($0) }) ?? own.first { vm.selectPart(part) }
                },
                onRemove: { vm.removeFromPlate(files[$0].id) },
                onAdd: onAddModel
            )
        }
    }

    private func supportsSubtitle(_ config: SliceConfig) -> String {
        guard config.supportEnabled else { return String(localized: "Off · enable for overhangs") }
        let style = supportStyleLabel(config.supportStyle)
        return String(localized: "On · \(style)") + (config.supportOnPlateOnly ? " · " + String(localized: "plate only") : "")
    }

    private func ensureDefaultMaterial(materials: [MaterialOption]) {
        if let current = vm.setupMaterial, materials.contains(where: { $0.key == current.key }) {
            return
        }
        if let first = materials.first {
            vm.setSetupMaterial(first)
        }
    }

    private func startLiveSlice() {
        guard let modelPath = vm.modelPath else { return }
        let process = vm.printSetupProcess(tier: vm.setupQuality) ?? ""
        let selected = vm.setupMaterial ?? vm.printSetupMaterials.first
        if let selected {
            vm.setSetupMaterial(selected)
        }
        let printerName = vm.config.printer ?? vm.printerProfiles.first ?? ""
        let filamentName = selected?.profile ?? vm.config.filament ?? vm.filamentProfiles.first ?? ""
        let overrides = vm.buildSliceOverridesIni(printerName: printerName)
        let partRows: [Float]? = {
            guard let mesh = vm.mesh, let poses = vm.partPoses else { return nil }
            return PartPlacement.poseRows(mesh, poses: poses, skipped: vm.partsSkipped)
        }()
        slicedForProfile = printerName
        if vm.selectedPrinter == nil {
            FirebaseTelemetry.logEvent("slice_without_printer", parameters: ["printer": printerName])
        }
        vm.applyTextModifiersForSlice()
        sliceFlow.startSlice(
            modelPath: modelPath,
            addedModels: vm.addedModels,
            fileFilaments: vm.fileFilaments,
            plateTitle: vm.plateTitle,
            printerName: printerName,
            filamentPlan: vm.sliceFilamentPlan(primary: filamentName),
            processName: process,
            overridesIni: overrides,
            modelTransform: vm.modelTransform,
            partPoseRows: partRows,
            partCount: vm.mesh?.partsForRendering.count ?? 0,
            allowModelShift: vm.allowModelShift,
            spools: vm.sliceSpools(),
            partSkip: vm.preparesPartSkip(printerName: printerName),
            gcodeHistory: gcodeHistory
        )
        vm.sliceOnScreen = true
    }

    /// Whether the G-code on screen can go to the printer. Closes it to say what to do first when it can't.
    private func canPrintSlice() -> Bool {
        if vm.selectedPrinter == nil {
            FirebaseTelemetry.logEvent("print_needs_printer")
            vm.sliceOnScreen = false
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(350))
                showConnect = true
            }
            return false
        }
        if let sliced = slicedForProfile, let now = vm.config.printer, !now.isEmpty, sliced != now {
            vm.sliceOnScreen = false
            resliceNotice = String(localized: "This G-code was sliced for \(sliced). Slice again for \(now) before printing.")
            return false
        }
        return true
    }
}

// MARK: - Colour swatches (`PrintSetupScreen.kt ColourDots`)

/// Small swatches for the spool colours a piece or plate prints in (nothing when empty).
private struct ColourDots: View {
    let hexes: [String]
    @Environment(\.appColorScheme) private var colors

    var body: some View {
        if !hexes.isEmpty {
            HStack(spacing: 3) {
                ForEach(Array(hexes.prefix(6).enumerated()), id: \.offset) { _, hex in
                    Circle()
                        .fill(filamentColor(hex) ?? colors.primary)
                        .frame(width: 10, height: 10)
                        .overlay(Circle().strokeBorder(colors.outline.opacity(0.45), lineWidth: 1))
                }
                if hexes.count > 6 {
                    Text("+\(hexes.count - 6)")
                        .font(.system(size: 10))
                        .foregroundStyle(colors.onSurfaceVariant)
                }
            }
        }
    }
}

// MARK: - Inline multi-plate picker (`PrintSetupScreen.kt:901 InlinePlatePickerStrip`)

private struct InlinePlatePickerStrip: View {
    let plates: [ThreeMFPlate]
    /// Spool colours each plate prints in; empty when the print is single-colour.
    let plateColours: [[String]]
    let selectedPlateIndex: Int?
    let onSelectPlate: (Int?) -> Void

    @Environment(\.appColorScheme) private var colors

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            Divider().overlay(Color.LanternGold.opacity(0.18))
            HStack(spacing: 4) {
                BrandSectionLabel(text: String(localized: "Model plates"))
                Text("· \(plates.count) plates")
                    .styled(Typography.bodySmall)
                    .foregroundStyle(colors.onSurfaceVariant)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(Array(plates.enumerated()), id: \.element.id) { idx, plate in
                        plateChip(
                            title: "\(plate.name) (\(plate.partIndices.count))",
                            swatches: idx < plateColours.count ? plateColours[idx] : [],
                            active: selectedPlateIndex == idx,
                            onTap: { onSelectPlate(idx) }
                        )
                    }
                    plateChip(
                        title: String(localized: "All"),
                        swatches: [],
                        active: selectedPlateIndex == nil,
                        onTap: { onSelectPlate(nil) }
                    )
                }
            }
        }
    }

    private func plateChip(title: String, swatches: [String], active: Bool, onTap: @escaping () -> Void) -> some View {
        Button(action: onTap) {
            HStack(spacing: 6) {
                Text(title)
                    .font(.system(size: 12, weight: active ? .semibold : .medium))
                    .foregroundStyle(active ? colors.onPrimaryContainer : colors.onSurface)
                    .lineLimit(1)
                ColourDots(hexes: swatches)
            }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(
                    active ? colors.primaryContainer : colors.surfaceVariant,
                    in: RoundedRectangle(cornerRadius: Radius.sm, style: .circular)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: Radius.sm, style: .circular)
                        .strokeBorder(active ? colors.primary : colors.outlineVariant, lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Copies (`PrintSetupScreen.kt CopiesRow`)

/// "Print two of these", right under the plate: how many of the selected part stand on it, with + for
/// one more and - to take one away. When the plate is full the row says so itself, where the finger
/// already is.
private struct CopiesRow: View {
    let count: Int
    /// Which part is counted, for a file that holds several; nil when there is just the one.
    let partName: String?
    let canAdd: Bool
    /// False when the plate has no room for one more.
    let onAdd: () -> Bool
    let onRemove: () -> Void

    @State private var plateFull = false
    @Environment(\.appColorScheme) private var colors

    var body: some View {
        let title = String(localized: "Copies")
        let shape = RoundedRectangle(cornerRadius: Radius.sm, style: .circular)
        HStack(spacing: 0) {
            Image(systemName: "plus.square.on.square")
                .font(.system(size: 12, weight: .semibold))
                .padding(.trailing, 6)
                .accessibilityHidden(true)
            Text(verbatim: plateFull
                ? String(localized: "No room for another copy")
                : partName.map { "\(title) · \($0)" } ?? title)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(plateFull ? colors.error : colors.onSurface)
                .lineLimit(plateFull ? 3 : 1)
                .frame(maxWidth: .infinity, alignment: .leading)
            stepButton("minus", label: String(localized: "Remove a copy"), enabled: count > 1) {
                plateFull = false
                onRemove()
            }
            Text(verbatim: "\(count)")
                .font(.system(size: 14, weight: .bold).monospacedDigit())
                .frame(minWidth: 24)
            stepButton("plus", label: String(localized: "Add a copy"), enabled: canAdd) {
                plateFull = !onAdd()
            }
        }
        .foregroundStyle(colors.onSurface)
        .padding(.leading, 12)
        .padding(.trailing, 2)
        .background(colors.surfaceVariant.opacity(0.55), in: shape)
        .overlay(shape.strokeBorder(Color.LanternGold.opacity(0.22), lineWidth: 1))
        .task(id: plateFull) {
            guard plateFull else { return }
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            if !Task.isCancelled { plateFull = false }
        }
    }

    private func stepButton(_ icon: String, label: String, enabled: Bool, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .bold))
                .frame(width: 44, height: 40)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.35)
        .accessibilityLabel(Text(verbatim: label))
    }
}

// MARK: - Models sharing the plate (`PrintSetupScreen.kt ModelsRow`)

/// The model files on the plate, once there are several: tap one to select it, or take it off again.
/// Either way there is a + to go and find another.
private struct ModelsRow: View {
    let names: [String]
    let selectedIndex: Int
    /// The model that is being read right now, to join these.
    let adding: String?
    let onSelect: (Int) -> Void
    let onRemove: (Int) -> Void
    let onAdd: () -> Void

    @Environment(\.appColorScheme) private var colors

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: Radius.sm, style: .circular)
        VStack(spacing: 0) {
            if names.count > 1 {
                HStack(spacing: 0) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 6) {
                            ForEach(Array(names.enumerated()), id: \.offset) { index, name in
                                chip(index, name)
                            }
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 5)
                    }
                    .modifier(SelectedChipVisible(selected: selectedIndex, count: names.count))
                    Button(action: onAdd) {
                        Image(systemName: "plus")
                            .font(.system(size: 14, weight: .bold))
                            .frame(width: 44, height: 40)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(adding != nil)
                    .opacity(adding == nil ? 1 : 0.35)
                    .accessibilityLabel("Add another model")
                }
                .padding(.trailing, 2)
            }
            if names.count < 2 || adding != nil {
                Button(action: onAdd) {
                    HStack(spacing: 6) {
                        if let adding {
                            ProgressView().controlSize(.mini)
                            Text("Adding \(adding)…")
                        } else {
                            Image(systemName: "plus")
                            Text("Add another model")
                        }
                    }
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(2)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, minHeight: 40, alignment: .leading)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .allowsHitTesting(adding == nil)
            }
        }
        .foregroundStyle(colors.onSurface)
        .background(colors.surfaceVariant.opacity(0.55), in: shape)
        .overlay(shape.strokeBorder(Color.LanternGold.opacity(0.22), lineWidth: 1))
    }

    private func chip(_ index: Int, _ name: String) -> some View {
        let selected = index == selectedIndex
        let shape = RoundedRectangle(cornerRadius: 10, style: .circular)
        return HStack(spacing: 0) {
            Button { onSelect(index) } label: {
                Text(name)
                    .font(.system(size: 12, weight: selected ? .bold : .semibold))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .frame(maxWidth: 160)
                    .padding(.leading, 10)
                    .frame(height: 34)
                    .contentShape(Rectangle())
            }
            .accessibilityAddTraits(selected ? .isSelected : [])
            Button { onRemove(index) } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .bold))
                    .frame(width: 34, height: 34)
                    .contentShape(Rectangle())
            }
            .disabled(adding != nil)
            .opacity(adding == nil ? 1 : 0.35)
            .accessibilityLabel("Remove \(name) from the plate")
        }
        .buttonStyle(.plain)
        .foregroundStyle(selected ? colors.onPrimaryContainer : colors.onSurface)
        .background(selected ? colors.primaryContainer : colors.surface, in: shape)
        .overlay(shape.strokeBorder(Color.LanternGold.opacity(selected ? 0.55 : 0.22), lineWidth: 1))
    }
}

/// Scrolls a row of chips to the selected one: what joins the plate is selected and goes to the far end.
private struct SelectedChipVisible: ViewModifier {
    let selected: Int
    let count: Int

    func body(content: Content) -> some View {
        ScrollViewReader { row in
            content.onChange(of: [selected, count], initial: true) {
                withAnimation { row.scrollTo(selected) }
            }
        }
    }
}

// MARK: - Inline multi-part strip (`PrintSetupScreen.kt:604`)

private struct InlinePartsStrip: View {
    let names: [String]
    /// Spool colours each piece prints in; empty when the print is single-colour.
    let partColours: [[String]]
    let selectedIndex: Int
    let skipped: Set<Int>
    let onSelect: (Int) -> Void
    let onTogglePrint: (Int) -> Void
    let onArrange: () -> Void
    let onPose: () -> Void
    let onManage: () -> Void

    @Environment(\.appColorScheme) private var colors

    var body: some View {
        let printingCount = names.indices.filter { !skipped.contains($0) }.count
        let selectedPrinted = !skipped.contains(selectedIndex)
        let selectedName = names.indices.contains(selectedIndex) ? names[selectedIndex] : String(localized: "Part \(selectedIndex + 1)")

        VStack(alignment: .leading, spacing: Space.sm) {
            Divider().overlay(Color.LanternGold.opacity(0.18))

            HStack(spacing: 4) {
                BrandSectionLabel(text: String(localized: "Parts"))
                    .fixedSize()
                Text("· \(printingCount) of \(names.count)")
                    .styled(Typography.bodySmall)
                    .foregroundStyle(colors.onSurfaceVariant)
                    .lineLimit(1)
                    .fixedSize()
                Spacer()
                Button(action: onArrange) {
                    HStack(spacing: 4) {
                        Image(systemName: "square.grid.2x2")
                            .font(.system(size: 13))
                        Text("Arrange")
                            .font(.system(size: 12, weight: .medium))
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                    }
                    .foregroundStyle(colors.primary)
                    .padding(.horizontal, 8)
                }
                .buttonStyle(.plain)

                Button(action: onManage) {
                    Text("Manage")
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                        .foregroundStyle(colors.primary)
                        .padding(.horizontal, 8)
                }
                .buttonStyle(.plain)
            }

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(Array(names.enumerated()), id: \.offset) { index, name in
                        let isSelected = index == selectedIndex
                        let isPrinted = !skipped.contains(index)
                        let shape = RoundedRectangle(cornerRadius: Radius.sm, style: .circular)
                        Button { onSelect(index) } label: {
                            HStack(spacing: 6) {
                                Circle()
                                    .fill(
                                        !isPrinted
                                            ? colors.outline.opacity(0.45)
                                            : (isSelected ? Color.LanternGold : Color.MossGreen)
                                    )
                                    .frame(width: 7, height: 7)
                                Text(name)
                                    .font(.system(size: 13, weight: isSelected ? .bold : .medium))
                                    .foregroundStyle(isPrinted ? colors.onSurface : colors.onSurfaceVariant)
                                    .strikethrough(!isPrinted)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                    .frame(maxWidth: 140, alignment: .leading)
                                ColourDots(hexes: index < partColours.count ? partColours[index] : [])
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(
                                isSelected
                                    ? colors.secondaryContainer
                                    : colors.surfaceVariant.opacity(isPrinted ? 0.55 : 0.28),
                                in: shape
                            )
                            .overlay(
                                shape.strokeBorder(
                                    isSelected ? Color.LanternGold : Color.LanternGold.opacity(0.16),
                                    lineWidth: isSelected ? 1.5 : 1
                                )
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .modifier(SelectedChipVisible(selected: selectedIndex, count: names.count))

            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 1) {
                    Text(selectedName)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(colors.onSurface)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    HStack(spacing: 6) {
                        Text(selectedPrinted ? "Included on plate" : "Skipped")
                            .font(.system(size: 11))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .foregroundStyle(selectedPrinted ? colors.onSurfaceVariant : colors.error)
                        ColourDots(hexes: selectedIndex < partColours.count ? partColours[selectedIndex] : [])
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Button { onTogglePrint(selectedIndex) } label: {
                    HStack(spacing: 5) {
                        Image(systemName: selectedPrinted ? "eye.slash" : "eye")
                            .font(.system(size: 13))
                        Text(selectedPrinted ? "Skip" : "Include")
                            .font(.system(size: 12, weight: .semibold))
                            .lineLimit(1)
                            .fixedSize()
                    }
                    .foregroundStyle(selectedPrinted ? colors.onSurface : colors.onErrorContainer)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(
                        selectedPrinted ? colors.surface : colors.errorContainer,
                        in: RoundedRectangle(cornerRadius: 10, style: .circular)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .circular)
                            .strokeBorder(Color.LanternGold.opacity(0.22), lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)

                Button(action: onPose) {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.up.and.down.and.arrow.left.and.right")
                            .font(.system(size: 13))
                        Text("Pose")
                            .font(.system(size: 12, weight: .semibold))
                            .lineLimit(1)
                            .fixedSize()
                    }
                    .foregroundStyle(colors.onPrimaryContainer)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(
                        colors.primaryContainer,
                        in: RoundedRectangle(cornerRadius: 10, style: .circular)
                    )
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(
                colors.surfaceVariant.opacity(0.48),
                in: RoundedRectangle(cornerRadius: Radius.sm, style: .circular)
            )
        }
    }
}

// MARK: - The colour of a part (`PrintSetupScreen.kt PartColourRow`)

/// The spools the selected part can print with. The one it does print with has a gold ring.
private struct PartColourRow: View {
    let choices: [SpoolChoice]
    let selected: FilamentSlot?
    let canReset: Bool
    let onSelect: (SpoolChoice) -> Void
    let onReset: () -> Void

    @Environment(\.appColorScheme) private var colors

    var body: some View {
        let multiCanvas = Set(choices.map(\.slot.canvasId)).count > 1
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                BrandSectionLabel(text: String(localized: "Part colour"))
                Spacer()
                if canReset {
                    Button(action: onReset) {
                        Text("Reset colour")
                            .font(.system(size: 12, weight: .semibold))
                            .lineLimit(1)
                            .foregroundStyle(colors.primary)
                            .padding(.horizontal, 8)
                    }
                    .buttonStyle(.plain)
                }
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(choices, id: \.slot) { choice in
                        let isSelected = choice.slot == selected
                        let shape = RoundedRectangle(cornerRadius: 10, style: .circular)
                        Button { onSelect(choice) } label: {
                            HStack(spacing: 6) {
                                ColourDots(hexes: [choice.colorHex])
                                Text(verbatim: "\(MultiColourMapping.formatSlotTag(choice.slot, multiCanvas: multiCanvas)) · \(choice.type)")
                                    .font(.system(size: 12, weight: isSelected ? .bold : .medium))
                                    .foregroundStyle(colors.onSurface)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 10)
                            .frame(minHeight: 40)
                            .background(isSelected ? colors.secondaryContainer : colors.surfaceVariant.opacity(0.55), in: shape)
                            .overlay(
                                shape.strokeBorder(
                                    isSelected ? Color.LanternGold : Color.LanternGold.opacity(0.16),
                                    lineWidth: isSelected ? 1.5 : 1
                                )
                            )
                            .contentShape(shape)
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                    }
                }
            }
        }
    }
}

// MARK: - Multi-part checklist sheet (`PrintSetupScreen.kt:801`)

private struct PartsSheet: View {
    let parts: [MeshPart]
    let poses: [ModelTransform]?
    let selectedIndex: Int
    let skipped: Set<Int>
    let onTogglePrint: (Int) -> Void
    let onSelectAll: () -> Void
    let onSelectNone: () -> Void
    let onArrange: () -> Void
    let onPosePart: (Int) -> Void
    let onDismiss: () -> Void

    @Environment(\.appColorScheme) private var colors

    var body: some View {
        let printing = parts.indices.filter { !skipped.contains($0) }.count

        VStack(alignment: .leading, spacing: Space.md) {
            HStack(spacing: 6) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Parts")
                        .styled(Typography.titleLarge)
                        .foregroundStyle(colors.onSurface)
                    Text("\(printing) of \(parts.count) will print")
                        .styled(Typography.bodySmall)
                        .foregroundStyle(colors.onSurfaceVariant)
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Button("All", action: onSelectAll)
                    .disabled(printing == parts.count)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(printing == parts.count ? colors.onSurfaceVariant.opacity(0.4) : colors.primary)
                    .buttonStyle(.plain)
                    .padding(.horizontal, 6)

                Button("None", action: onSelectNone)
                    .disabled(printing == 0)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(printing == 0 ? colors.onSurfaceVariant.opacity(0.4) : colors.primary)
                    .buttonStyle(.plain)
                    .padding(.horizontal, 6)
            }

            BrandButton(
                text: String(localized: "Auto-arrange on plate"),
                onClick: onArrange,
                role: .Tonal,
                icon: "square.grid.2x2",
                height: ButtonSize.Small,
                fullWidth: true
            )

            ScrollView {
                LazyVStack(spacing: 8) {
                    ForEach(Array(parts.enumerated()), id: \.offset) { index, part in
                        let printed = !skipped.contains(index)
                        let isSelected = index == selectedIndex
                        let pose = (poses?.indices.contains(index) == true ? poses?[index] : nil) ?? ModelTransform()
                        let half = part.footprint(pose)
                        let shape = RoundedRectangle(cornerRadius: Radius.sm, style: .circular)

                        HStack(spacing: 8) {
                            Button { onTogglePrint(index) } label: {
                                HStack(spacing: 10) {
                                    Image(systemName: printed ? "checkmark.square.fill" : "square")
                                        .font(.system(size: 20))
                                        .foregroundStyle(printed ? colors.primary : colors.onSurfaceVariant)

                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(part.name)
                                            .font(.system(size: 14, weight: .semibold))
                                            .foregroundStyle(printed ? colors.onSurface : colors.onSurfaceVariant)
                                            .strikethrough(!printed)
                                            .lineLimit(1)
                                            .truncationMode(.middle)
                                        Text(verbatim: "\(format1(half[0] * 2)) × \(format1(half[1] * 2)) × \(format1(half[2] * 2)) mm")
                                            .font(.system(size: 11))
                                            .foregroundStyle(colors.onSurfaceVariant)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                }
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)

                            Button("Pose") { onPosePart(index) }
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(colors.primary)
                                .buttonStyle(.plain)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 4)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 8)
                        .background(
                            colors.surfaceVariant.opacity(printed ? 0.45 : 0.2),
                            in: shape
                        )
                        .overlay(
                            shape.strokeBorder(
                                isSelected ? Color.LanternGold : Color.LanternGold.opacity(0.14),
                                lineWidth: isSelected ? 1.5 : 1
                            )
                        )
                    }
                }
            }

            BrandButton(
                text: String(localized: "Done"),
                onClick: onDismiss,
                role: .Primary,
                height: ButtonSize.Medium,
                fullWidth: true
            )
        }
        .padding(.horizontal, Space.lg)
        .padding(.vertical, Space.md)
        .background(colors.surface)
    }
}

// MARK: - AMS filament map (`PrintSetupScreen.kt:931`)

private struct AmsFilamentMapSection: View {
    let assignments: [ResolvedFilamentAssignment]
    /// Multi-plate files: the plates each filament index is used on.
    let plateNamesByFilament: [Int: [String]]
    /// The plate being sliced (name, filament indices it uses); nil for all plates / one plate.
    let currentPlate: (name: String, filaments: Set<Int>)?
    let reportedTrays: [LoadedTray]
    let hasCustomMapping: Bool
    let isLocalWithoutTrays: Bool
    let onSelectSlot: (Int, FilamentSlot) -> Void
    /// The Filament profile choices for a spool of the given type, its material family first.
    let profileOptionsFor: (String) -> [String]
    let onSelectProfile: (LoadedTray, String) -> Void
    let onAutoMatch: () -> Void
    let onEnterAccessCode: () -> Void

    @Environment(\.appColorScheme) private var colors

    /// The reported spools the visible rows print from, once each, with the preset they resolved to.
    private func usedSpools(
        _ rows: [ResolvedFilamentAssignment],
        _ trayBySlot: [FilamentSlot: LoadedTray]
    ) -> [(tray: LoadedTray, preset: String)] {
        var seen = Set<FilamentSlot>()
        return rows.compactMap { a in
            guard let tray = trayBySlot[a.slot], seen.insert(a.slot).inserted else { return nil }
            return (tray, a.preset)
        }
    }

    private func isOnCurrentPlate(_ a: ResolvedFilamentAssignment) -> Bool {
        guard let currentPlate else { return true }
        return currentPlate.filaments.contains(a.modelIndex)
    }

    private func rowSubtitle(_ a: ResolvedFilamentAssignment) -> String {
        if let currentPlate, !currentPlate.filaments.contains(a.modelIndex) {
            return String(localized: "\(a.modelType) · not on \(currentPlate.name)")
        }
        if let plates = plateNamesByFilament[a.modelIndex], !plates.isEmpty {
            return "\(a.modelType) · \(plates.joined(separator: ", "))"
        }
        return a.modelType
    }

    var body: some View {
        let slots = MultiColourMapping.availableSlots(reported: reportedTrays)
        let trayBySlot = Dictionary(
            uniqueKeysWithValues: reportedTrays.map { (FilamentSlot(canvasId: $0.canvasId, trayId: $0.trayId), $0) }
        )
        let multiCanvas = Set(slots.map(\.canvasId)).count > 1
        let used = assignments.filter(\.used)
        let visibleRows = used.isEmpty ? assignments : used

        VStack(alignment: .leading, spacing: Space.sm) {
            HStack(spacing: 6) {
                BrandSectionLabel(text: String(localized: "Filament map"))
                Text("· \(visibleRows.count) colours")
                    .styled(Typography.bodySmall)
                    .foregroundStyle(colors.onSurfaceVariant)
                Spacer()
                if hasCustomMapping && !reportedTrays.isEmpty {
                    Button("Auto-match", action: onAutoMatch)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(colors.primary)
                        .buttonStyle(.plain)
                }
            }

            if visibleRows.count > slots.count {
                Text("This model uses \(visibleRows.count) colours, while \(slots.count) AMS slots are available — extra colours share a slot.")
                    .font(.system(size: 12))
                    .foregroundStyle(colors.onSurfaceVariant)
            }

            ForEach(visibleRows, id: \.modelIndex) { assignment in
                FilamentSlotRow(
                    assignment: assignment,
                    subtitle: rowSubtitle(assignment),
                    trays: reportedTrays,
                    onSelectSlot: { onSelectSlot(assignment.modelIndex, $0) }
                )
                // A colour the plate being sliced does not use is still mappable, just faded.
                .opacity(isOnCurrentPlate(assignment) ? 1 : 0.5)
            }

            // One Filament profile row per spool the map uses: a tray only reports its type, so "PETG"
            // could be Rapid PETG, PETG HF, ... and the preset it slices with is a guess.
            ForEach(usedSpools(visibleRows, trayBySlot), id: \.tray) { spool in
                let type = spool.tray.type.isEmpty ? spool.tray.name : spool.tray.type
                let options = profileOptionsFor(type)
                if options.count > 1 {
                    DropdownRow(
                        label: String(localized: "\(MultiColourMapping.formatSlotTag(FilamentSlot(canvasId: spool.tray.canvasId, trayId: spool.tray.trayId), multiCanvas: multiCanvas)) filament profile"),
                        options: options.map { MenuOption(label: MaterialOption.friendlyMaterial($0), value: $0) },
                        selected: spool.preset,
                        onSelect: { onSelectProfile(spool.tray, $0) }
                    )
                }
            }

            if isLocalWithoutTrays {
                Text("The printer didn't report its loaded AMS spools — mapping to Slots 1–4 directly.")
                    .font(.system(size: 12))
                    .foregroundStyle(colors.onSurfaceVariant)
                Button("Enter the printer's access code to load its spools", action: onEnterAccessCode)
                    .buttonStyle(.plain)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(colors.primary)
            }
        }
    }
}

// MARK: - Warning banner (`PrintSetupScreen.kt:1122`)

private struct WarningBanner: View {
    let title: String
    let detail: String
    var actionLabel: String? = nil
    var onAction: (() -> Void)? = nil
    @Environment(\.appColorScheme) private var colors

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 20))
                    .foregroundStyle(colors.onErrorContainer)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(colors.onErrorContainer)
                    Text(detail)
                        .font(.system(size: 12))
                        .foregroundStyle(colors.onErrorContainer)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let actionLabel, let onAction {
                BrandButton(
                    text: actionLabel,
                    onClick: onAction,
                    role: .Secondary,
                    icon: "arrow.down.right.and.arrow.up.left",
                    height: 36
                )
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity)
        .background(colors.errorContainer, in: RoundedRectangle(cornerRadius: 14, style: .circular))
    }
}

// MARK: - Fullscreen pose editor (`PrintSetupScreen.kt:1237`)

private enum FullscreenPoseTool: String, CaseIterable {
    case text = "Text"
    case scale = "Scale"
    case face = "Face"
    case rotate = "Rotate"
    case mirror = "Mirror"
    case move = "Move"

    /// Localized tab title (the raw value stays the stable English id).
    var label: String {
        switch self {
        case .text: String(localized: "Text")
        case .scale: String(localized: "Scale")
        case .face: String(localized: "Face")
        case .rotate: String(localized: "Rotate")
        case .mirror: String(localized: "Mirror")
        case .move: String(localized: "Move")
        }
    }
}

private struct PrintSetupPoseSheet: View {
    @ObservedObject var vm: PrintSetupViewModel
    let volume: PrintVolume
    var initialTool: FullscreenPoseTool = .scale
    var extruderColors: [String] = []
    let onClose: () -> Void

    @State private var activeTool: FullscreenPoseTool
    @State private var lockAspect: Bool = true
    @State private var errorMessage: String?

    private let step: Float = 5

    init(
        vm: PrintSetupViewModel,
        volume: PrintVolume,
        initialTool: FullscreenPoseTool = .scale,
        extruderColors: [String] = [],
        onClose: @escaping () -> Void
    ) {
        self.vm = vm
        self.volume = volume
        self.initialTool = initialTool
        self.extruderColors = extruderColors
        self.onClose = onClose
        self._activeTool = State(initialValue: initialTool)
    }

    var body: some View {
        let parts = vm.mesh?.partsForRendering ?? []
        let partPose: ModelTransform? = {
            guard let poses = vm.partPoses,
                  poses.count == parts.count,
                  parts.count > 1,
                  poses.indices.contains(vm.selectedPart)
            else { return nil }
            return poses[vm.selectedPart]
        }()
        let pose = partPose ?? vm.modelTransform
        let partTitle: String? = partPose != nil && parts.indices.contains(vm.selectedPart)
            ? parts[vm.selectedPart].name
            : nil
        let footprint: [Float] = {
            if let partPose, parts.indices.contains(vm.selectedPart) {
                return parts[vm.selectedPart].footprint(partPose).map { $0 * 2 }
            }
            if let mesh = vm.mesh {
                let halfX = (mesh.maxX - mesh.minX) / 2
                let halfY = (mesh.maxY - mesh.minY) / 2
                let halfZ = (mesh.maxZ - mesh.minZ) / 2
                return pose.extents(halfX, halfY, halfZ).map { $0 * 2 }
            }
            return [0, 0, 0]
        }()

        ZStack {
            Color(argb: 0xFF1A1C20).ignoresSafeArea()

            if let mesh = vm.mesh {
                let activePoses: [ModelTransform] = {
                    if let pp = vm.partPoses, pp.count == parts.count, parts.count > 1 { return pp }
                    return [vm.modelTransform]
                }()
                ModelPreview3DView(
                    mesh: mesh,
                    volume: volume,
                    poses: activePoses,
                    skipped: vm.partsSkipped,
                    selectedPart: vm.selectedPart,
                    plateColorHex: vm.plateColorHex(for: vm.setupPlate),
                    modelColorHex: vm.config.filamentColor ?? "#D94F3D",
                    extruderColors: extruderColors,
                    darkBackground: true,
                    textOverlays: vm.textOverlays(mesh: mesh, poses: activePoses, volume: volume),
                    // Tap-to-place only while the Text tool is open: move the active stamp there,
                    // or start one when there is none.
                    onSurfaceTap: activeTool == .text ? { hit in
                        if let activeId = vm.selectedTextStampId ?? vm.textStamps.last?.id {
                            vm.moveTextStampToHit(activeId, hit)
                        } else {
                            vm.addTextStampFromHit(hit, suggestedSizeMm: suggestedTextSizeMm(footprint))
                        }
                    } : nil
                )
                .ignoresSafeArea()
            }

            VStack {
                // Top readout + close
                VStack(spacing: 8) {
                    HStack(spacing: 10) {
                        OrientationCard(pose: pose, footprint: footprint, title: partTitle)
                            .frame(maxWidth: .infinity)

                        Button(action: onClose) {
                            Image(systemName: "xmark")
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(Color(argb: 0xFF1A1C20))
                                .frame(width: 44, height: 44)
                                .background(.white.opacity(0.9), in: Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Close")
                    }

                    if let errorMessage {
                        Text(errorMessage)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .background(Color(argb: 0xFFB3261E), in: RoundedRectangle(cornerRadius: 12, style: .circular))
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)

                Spacer()

                // Bottom dark tool dock
                VStack(spacing: 12) {
                    if parts.count > 1 {
                        partSwitcher(parts: parts)
                    }

                    HStack(spacing: 6) {
                        HStack(spacing: 3) {
                            ForEach(FullscreenPoseTool.allCases, id: \.self) { tool in
                                let active = tool == activeTool
                                Button { activeTool = tool } label: {
                                    Text(tool.label)
                                        .font(.system(size: 12, weight: active ? .bold : .medium))
                                        .lineLimit(1)
                                        .allowsTightening(true)
                                        .minimumScaleFactor(0.55)
                                        .foregroundStyle(active ? Color(argb: 0xFF1A1C20) : .white.opacity(0.8))
                                        .frame(maxWidth: .infinity)
                                        .frame(minHeight: 38)
                                        .background(
                                            active ? Color.white : Color.clear,
                                            in: RoundedRectangle(cornerRadius: 10, style: .circular)
                                        )
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(3)
                        .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: Radius.sm, style: .circular))

                        // An icon, not the word: "Zurücksetzen" / "Réinitialiser" left the six tabs too
                        // little room and broke their labels mid-word.
                        Button {
                            errorMessage = nil
                            if activeTool == .text {
                                vm.clearTextStamps()
                                return
                            }
                            if partPose != nil, let poses = vm.partPoses {
                                apply(
                                    PartCopies.resetPose(
                                        parts, poses, index: vm.selectedPart,
                                        printed: Set(parts.indices).subtracting(vm.partsSkipped),
                                        plateW: volume.width, plateH: volume.depth
                                    ),
                                    parts: parts, isPart: true
                                )
                            } else {
                                vm.resetModelTransform()
                            }
                        } label: {
                            Image(systemName: "arrow.counterclockwise")
                                .font(.system(size: 15, weight: .semibold))
                                .frame(width: 36, height: 38)
                                .contentShape(Rectangle())
                        }
                        .foregroundStyle(Color(argb: 0xFFFFB49E))
                        .buttonStyle(.plain)
                        .accessibilityLabel(Text("Reset"))
                    }

                    toolControls(pose: pose, parts: parts, isPart: partPose != nil, footprint: footprint)
                }
                .padding(14)
                .background(Color(argb: 0xE81C2026), in: RoundedRectangle(cornerRadius: Radius.lg, style: .circular))
                .overlay(
                    RoundedRectangle(cornerRadius: Radius.lg, style: .circular)
                        .strokeBorder(Color.LanternGold.opacity(0.25), lineWidth: 1)
                )
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
            }
        }
        // Entering the Text tool never adds a stamp by itself: text is only placed by "+ Add" or
        // a tap on the model.
    }

    /// `suggestedTextSizeMm`: about a quarter of the narrower plate footprint, 5-18 mm.
    private func suggestedTextSizeMm(_ footprint: [Float]) -> Float {
        let minSpan = max(min(footprint.first ?? 10, footprint.count > 1 ? footprint[1] : 10), 10)
        return min(max(minSpan * 0.28, 5), 18)
    }

    private func placeTextOnTop(isPart: Bool, footprint: [Float]) {
        guard let mesh = vm.mesh else { return }
        let parts = mesh.partsForRendering
        let poses: [ModelTransform] = {
            if let pp = vm.partPoses, pp.count == parts.count, parts.count > 1 { return pp }
            return [vm.modelTransform]
        }()
        guard let hit = TextOverlayGeometry.defaultTopSurfaceHit(
            mesh: mesh,
            poses: poses,
            skipped: vm.partsSkipped,
            volume: volume,
            preferredPartIndex: isPart ? vm.selectedPart : -1
        ) else { return }
        vm.addTextStampFromHit(hit, suggestedSizeMm: suggestedTextSizeMm(footprint))
    }

    private func partSwitcher(parts: [MeshPart]) -> some View {
        let activeIdx = min(max(vm.selectedPart, 0), parts.count - 1)
        let activePrinted = !vm.partsSkipped.contains(activeIdx)
        return HStack(spacing: 4) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(Array(parts.enumerated()), id: \.offset) { index, part in
                        let isSel = index == activeIdx
                        let isPrinted = !vm.partsSkipped.contains(index)
                        Button { vm.selectPart(index) } label: {
                            Text(part.name)
                                .font(.system(size: 12, weight: isSel ? .bold : .medium))
                                .foregroundStyle(
                                    isSel ? Color(argb: 0xFF1A1C20) : (isPrinted ? .white : .white.opacity(0.45))
                                )
                                .strikethrough(!isPrinted)
                                .lineLimit(1)
                                .truncationMode(.middle)
                                .frame(maxWidth: 120)
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .background(
                                    isSel ? Color.LanternGold : .white.opacity(isPrinted ? 0.14 : 0.06),
                                    in: RoundedRectangle(cornerRadius: 10, style: .circular)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .modifier(SelectedChipVisible(selected: activeIdx, count: parts.count))
            Button {
                errorMessage = vm.duplicatePart(activeIdx, plateW: volume.width, plateH: volume.depth)
                    ? nil
                    : String(localized: "No room for another copy")
            } label: {
                Image(systemName: "plus.square.on.square")
                    .font(.system(size: 16))
                    .foregroundStyle(.white.opacity(activePrinted ? 1 : 0.35))
                    .frame(width: 36, height: 36)
            }
            .buttonStyle(.plain)
            .disabled(!activePrinted)
            .accessibilityLabel(Text("Add a copy"))

            if parts[activeIdx].copyOf != nil {
                Button {
                    errorMessage = nil
                    vm.removeCopy(activeIdx, plateW: volume.width, plateH: volume.depth)
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 16))
                        .foregroundStyle(.white)
                        .frame(width: 36, height: 36)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("Remove a copy"))
            }

            Button { vm.setPartPrinted(activeIdx, !activePrinted, plateW: volume.width, plateH: volume.depth) } label: {
                Image(systemName: activePrinted ? "eye" : "eye.slash")
                    .font(.system(size: 16))
                    .foregroundStyle(activePrinted ? .white : Color(argb: 0xFFFFB49E))
                    .frame(width: 36, height: 36)
            }
            .buttonStyle(.plain)

            Button { vm.arrangeParts(plateW: volume.width, plateH: volume.depth) } label: {
                Image(systemName: "square.grid.2x2")
                    .font(.system(size: 16))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
            }
            .buttonStyle(.plain)
        }
    }

    @ViewBuilder
    private func toolControls(pose: ModelTransform, parts: [MeshPart], isPart: Bool, footprint: [Float]) -> some View {
        switch activeTool {
        case .text:
            TextEngravePanel(
                stamps: vm.textStamps,
                selectedId: vm.selectedTextStampId,
                warnings: vm.textWarnings(),
                amsColorsHex: vm.activeMultiColourAssignments().map(\.spoolColorHex),
                onSelectStamp: { vm.selectTextStamp($0) },
                onAddStamp: { placeTextOnTop(isPart: isPart, footprint: footprint) },
                onDeleteStamp: { vm.removeTextStamp($0) },
                onUpdateStamp: { id, fn in vm.updateTextStamp(id, fn) }
            )
        case .scale:
            scaleControls(pose: pose, parts: parts, isPart: isPart)
        case .face:
            VStack(spacing: 6) {
                HStack(spacing: 6) {
                    faceChip(.bottom, current: pose) { apply(pose.forFace(.bottom), parts: parts, isPart: isPart) }
                    faceChip(.top, current: pose) { apply(pose.forFace(.top), parts: parts, isPart: isPart) }
                    faceChip(.front, current: pose) { apply(pose.forFace(.front), parts: parts, isPart: isPart) }
                }
                HStack(spacing: 6) {
                    faceChip(.back, current: pose) { apply(pose.forFace(.back), parts: parts, isPart: isPart) }
                    faceChip(.left, current: pose) { apply(pose.forFace(.left), parts: parts, isPart: isPart) }
                    faceChip(.right, current: pose) { apply(pose.forFace(.right), parts: parts, isPart: isPart) }
                }
                Button {
                    guard let m = vm.mesh,
                          let result = AutoOrientSolver.solve(
                              mesh: m,
                              partIndex: isPart ? vm.selectedPart : nil,
                              currentTransform: pose
                          )
                    else { return }
                    var oriented = pose
                    oriented.rotX = result.rotX
                    oriented.rotY = result.rotY
                    oriented.rotZ = result.rotZ
                    apply(oriented.normalized(), parts: parts, isPart: isPart)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "sparkles")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(Color.LanternGold)
                        Text("Auto-orient (best flat base)")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 10)
                    .background(Color.LanternGold.opacity(0.20), in: RoundedRectangle(cornerRadius: 10, style: .circular))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .circular)
                            .strokeBorder(Color.LanternGold.opacity(0.55), lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
            }
        case .rotate:
            HStack {
                ForEach(ModelTransform.Axis.allCases, id: \.self) { axis in
                    let label = String(axis.rawValue).uppercased()
                    let tint: Color = {
                        switch axis {
                        case .x: Color(argb: 0xFFD32F2F)
                        case .y: Color(argb: 0xFF388E3C)
                        case .z: Color(argb: 0xFF1976D2)
                        }
                    }()
                    VStack(spacing: 4) {
                        Button { apply(pose.rotated(axis), parts: parts, isPart: isPart) } label: {
                            Image(systemName: "rotate.right")
                                .font(.system(size: 18, weight: .bold))
                                .foregroundStyle(tint)
                                .frame(width: 44, height: 44)
                                .background(.white.opacity(0.88), in: Circle())
                        }
                        .buttonStyle(.plain)
                        Text("\(label) +90°")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.white.opacity(0.85))
                    }
                    .frame(maxWidth: .infinity)
                }
            }
        case .mirror:
            HStack(spacing: 8) {
                mirrorChip(String(localized: "Mirror X"), selected: pose.mirrorX) { apply(pose.mirrored(.x), parts: parts, isPart: isPart) }
                mirrorChip(String(localized: "Mirror Y"), selected: pose.mirrorY) { apply(pose.mirrored(.y), parts: parts, isPart: isPart) }
                mirrorChip(String(localized: "Mirror Z"), selected: pose.mirrorZ) { apply(pose.mirrored(.z), parts: parts, isPart: isPart) }
            }
        case .move:
            VStack(spacing: 6) {
                moveButton("arrow.up", label: String(localized: "Move up")) { apply(pose.nudged(0, step), parts: parts, isPart: isPart) }
                HStack(spacing: 20) {
                    moveButton("arrow.left", label: String(localized: "Move left")) { apply(pose.nudged(-step, 0), parts: parts, isPart: isPart) }
                    Text(verbatim: "\(Int(step)) mm")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(0.72))
                    moveButton("arrow.right", label: String(localized: "Move right")) { apply(pose.nudged(step, 0), parts: parts, isPart: isPart) }
                }
                moveButton("arrow.down", label: String(localized: "Move down")) { apply(pose.nudged(0, -step), parts: parts, isPart: isPart) }
            }
        }
    }

    private func scaleControls(pose: ModelTransform, parts: [MeshPart], isPart: Bool) -> some View {
        let presets: [(String, Float)] = [("50%", 0.5), ("75%", 0.75), ("100%", 1.0), ("125%", 1.25), ("150%", 1.5), ("200%", 2.0)]
        return VStack(spacing: 10) {
            HStack(spacing: 8) {
                Button {
                    lockAspect.toggle()
                    if lockAspect {
                        apply(pose.scaledUniform(pose.scaleX), parts: parts, isPart: isPart)
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: lockAspect ? "lock.fill" : "lock.open.fill")
                            .font(.system(size: 12, weight: .semibold))
                        Text(lockAspect ? "Uniform" : "Per-axis")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .foregroundStyle(lockAspect ? Color(argb: 0xFF1A1C20) : .white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(lockAspect ? Color.LanternGold : .white.opacity(0.14), in: Capsule())
                }
                .buttonStyle(.plain)

                Spacer()

                Button {
                    guard let mesh = vm.mesh else { return }
                    if vm.laidOutByApp {
                        // One piece cannot have the plate to itself: they all fill it together.
                        errorMessage = nil
                        vm.fitModelToPlate(volume)
                        return
                    }
                    let fitted: ModelTransform
                    if isPart, parts.indices.contains(vm.selectedPart) {
                        let p = parts[vm.selectedPart]
                        fitted = pose.fittedToPlate(
                            halfX: p.halfX, halfY: p.halfY, halfZ: p.halfZ,
                            plateW: volume.width, plateD: volume.depth, plateH: volume.height
                        )
                    } else {
                        let halfX = (mesh.maxX - mesh.minX) / 2
                        let halfY = (mesh.maxY - mesh.minY) / 2
                        let halfZ = (mesh.maxZ - mesh.minZ) / 2
                        fitted = pose.fittedToPlate(
                            halfX: halfX, halfY: halfY, halfZ: halfZ,
                            plateW: volume.width, plateD: volume.depth, plateH: volume.height
                        )
                    }
                    apply(fitted, parts: parts, isPart: isPart)
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.down.right.and.arrow.up.left")
                            .font(.system(size: 11, weight: .semibold))
                        Text("Fit to plate")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(.white.opacity(0.14), in: Capsule())
                }
                .buttonStyle(.plain)
            }

            if lockAspect {
                HStack(spacing: 10) {
                    Text("\(Int((pose.scaleX * 100).rounded()))%")
                        .font(.system(size: 13, weight: .bold).monospacedDigit())
                        .foregroundStyle(Color.LanternGold)
                        .frame(width: 48, alignment: .leading)
                    Slider(
                        value: Binding(
                            get: { Double(pose.scaleX) },
                            set: { apply(pose.scaledUniform(Float($0)), parts: parts, isPart: isPart) }
                        ),
                        in: 0.25...3.0,
                        step: 0.05
                    )
                    .tint(Color.LanternGold)
                }

                HStack(spacing: 6) {
                    ForEach(presets, id: \.0) { label, factor in
                        let selected = abs(pose.scaleX - factor) < 0.01 && pose.isUniformScale
                        Button {
                            apply(pose.scaledUniform(factor), parts: parts, isPart: isPart)
                        } label: {
                            Text(label)
                                .font(.system(size: 11, weight: selected ? .bold : .medium))
                                .foregroundStyle(selected ? Color(argb: 0xFF1A1C20) : .white)
                                .frame(maxWidth: .infinity)
                                .frame(minHeight: 32)
                                .background(
                                    selected ? Color.LanternGold : .white.opacity(0.12),
                                    in: RoundedRectangle(cornerRadius: 8, style: .circular)
                                )
                        }
                        .buttonStyle(.plain)
                    }
                }
            } else {
                VStack(spacing: 8) {
                    axisScaleRow(label: "X", value: pose.scaleX, color: Color(argb: 0xFFEF5350)) {
                        apply(pose.scaled(.x, factor: $0), parts: parts, isPart: isPart)
                    }
                    axisScaleRow(label: "Y", value: pose.scaleY, color: Color(argb: 0xFF66BB6A)) {
                        apply(pose.scaled(.y, factor: $0), parts: parts, isPart: isPart)
                    }
                    axisScaleRow(label: "Z", value: pose.scaleZ, color: Color(argb: 0xFF42A5F5)) {
                        apply(pose.scaled(.z, factor: $0), parts: parts, isPart: isPart)
                    }
                }
            }
        }
    }

    private func axisScaleRow(label: String, value: Float, color: Color, onChange: @escaping (Float) -> Void) -> some View {
        HStack(spacing: 8) {
            Text(label)
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(color)
                .frame(width: 18)
            Slider(
                value: Binding(
                    get: { Double(value) },
                    set: { onChange(Float($0)) }
                ),
                in: 0.25...3.0,
                step: 0.05
            )
            .tint(color)
            Text("\(Int((value * 100).rounded()))%")
                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                .foregroundStyle(.white)
                .frame(width: 44, alignment: .trailing)
        }
    }

    private func faceChip(_ face: ModelTransform.Face, current: ModelTransform, onClick: @escaping () -> Void) -> some View {
        let selected = current.downFace() == face
        return Button(action: onClick) {
            Text(face.label)
                .font(.system(size: 12, weight: selected ? .bold : .medium))
                .foregroundStyle(selected ? Color(argb: 0xFF1A1C20) : .white)
                .frame(maxWidth: .infinity)
                .frame(minHeight: 40)
                .background(
                    selected ? Color.LanternGold : .white.opacity(0.12),
                    in: RoundedRectangle(cornerRadius: 10, style: .circular)
                )
        }
        .buttonStyle(.plain)
    }

    private func mirrorChip(_ label: String, selected: Bool, onClick: @escaping () -> Void) -> some View {
        Button(action: onClick) {
            Text(label)
                .font(.system(size: 13, weight: selected ? .bold : .medium))
                .foregroundStyle(selected ? Color(argb: 0xFF1A1C20) : .white)
                .frame(maxWidth: .infinity)
                .frame(minHeight: 44)
                .background(
                    selected ? Color.LanternGold : .white.opacity(0.12),
                    in: RoundedRectangle(cornerRadius: 10, style: .circular)
                )
        }
        .buttonStyle(.plain)
    }

    private func moveButton(_ icon: String, label: String, onClick: @escaping () -> Void) -> some View {
        Button(action: onClick) {
            Image(systemName: icon)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(Color(argb: 0xFF1A1C20))
                .frame(width: 44, height: 44)
                .background(.white.opacity(0.9), in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
    }

    private func apply(_ next: ModelTransform, parts: [MeshPart], isPart: Bool) {
        errorMessage = nil
        guard let mesh = vm.mesh else { return }
        if isPart, let now = vm.partPoses, now.indices.contains(vm.selectedPart), parts.indices.contains(vm.selectedPart) {
            let part = parts[vm.selectedPart]
            let was = now[vm.selectedPart]
            var pose = next
            if next.offsetX == was.offsetX, next.offsetY == was.offsetY, !vm.laidOutByApp {
                // Resized or turned next to the edge: slide inward instead of hanging over it.
                pose = next.clampedOffsetToPlate(
                    halfX: part.halfX, halfY: part.halfY, halfZ: part.halfZ,
                    plateW: volume.width, plateD: volume.depth
                )
            }
            guard let layout = vm.layoutWithPose(vm.selectedPart, pose, plateW: volume.width, plateH: volume.depth),
                  plateHolds(layout, insteadOf: now, parts: parts),
                  part.overhangMm(layout[vm.selectedPart], plateW: volume.width, plateH: volume.depth)
                      <= part.overhangMm(was, plateW: volume.width, plateH: volume.depth) + 0.05
            else {
                errorMessage = String(localized: "\(part.name) doesn't fit on the build plate in that pose")
                return
            }
            vm.setPartPose(vm.selectedPart, pose, plateW: volume.width, plateH: volume.depth)
        } else {
            let halfX = (mesh.maxX - mesh.minX) / 2
            let halfY = (mesh.maxY - mesh.minY) / 2
            let halfZ = (mesh.maxZ - mesh.minZ) / 2
            let fits = next.withinPlate(
                pivotX: mesh.centerX,
                pivotY: mesh.centerY,
                halfX: halfX,
                halfY: halfY,
                halfZ: halfZ,
                plateMinX: 0,
                plateMaxX: volume.width,
                plateMinY: 0,
                plateMaxY: volume.depth,
                epsilon: 0.5
            ) && (next.extents(halfX, halfY, halfZ)[2] * 2 <= volume.height + 0.5)
            guard fits else {
                errorMessage = String(localized: "That pose doesn't fit on the build plate")
                return
            }
            vm.setModelTransform(next)
        }
    }

    /// The build volume holds the pieces in `next`, or they are no bigger than in `now`: a layout that is
    /// too big already (a smaller printer was picked since) can then be made smaller step by step.
    private func plateHolds(_ next: [ModelTransform], insteadOf now: [ModelTransform], parts: [MeshPart]) -> Bool {
        let included = parts.indices.map { !vm.partsSkipped.contains($0) }
        let size = PartPlacement.unionFootprint(parts, next, included: included)
        let was = PartPlacement.unionFootprint(parts, now, included: included)
        let height = PartPlacement.printedHeightMm(parts, next, skipped: vm.partsSkipped)
        let heightWas = PartPlacement.printedHeightMm(parts, now, skipped: vm.partsSkipped)
        return size.width <= max(volume.width, was.width) + 0.05
            && size.depth <= max(volume.depth, was.depth) + 0.05
            && height <= max(volume.height, heightWas) + 0.05
    }
}

private struct OrientationCard: View {
    let pose: ModelTransform
    let footprint: [Float]
    let title: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            let prefix = title.map { "\($0) · " } ?? ""
            Text(verbatim: "\(prefix)\(Int(pose.rotX))° X · \(Int(pose.rotY))° Y · \(Int(pose.rotZ))° Z")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
            Text("\(format1(footprint[0])) × \(format1(footprint[1])) mm on plate · \(format1(footprint[2])) mm tall")
                .font(.system(size: 11))
                .foregroundStyle(.white.opacity(0.75))
                .lineLimit(1)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color(argb: 0xE81C2026), in: RoundedRectangle(cornerRadius: 14, style: .circular))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .circular)
                .strokeBorder(Color.LanternGold.opacity(0.25), lineWidth: 1)
        )
    }
}

private func format1(_ v: Float) -> String {
    displayDecimal(v, digits: 1)
}

/// Display name of a build-plate key ("Textured" / "Smooth"); the key itself is persisted.
func plateTypeLabel(_ plate: String) -> String {
    switch plate {
    case "Textured": return String(localized: "Textured")
    case "Smooth": return String(localized: "Smooth")
    default: return plate
    }
}

/// Display name of a quality tier key ("Draft" / "Standard" / "Quality"); the key itself is persisted.
func qualityTierLabel(_ tier: String) -> String {
    switch tier {
    case "Draft": return String(localized: "Draft")
    case "Standard": return String(localized: "Standard")
    case "Quality": return String(localized: "Quality tier: fine")
    default: return tier
    }
}

struct ModelFilesToSave: Identifiable {
    let id = UUID()
    let urls: [URL]
}

/// The system's dialog for saving copies of files to a folder in Files.
struct ModelFileSaver: UIViewControllerRepresentable {
    let urls: [URL]
    let onSaved: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onSaved: onSaved) }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let picker = UIDocumentPickerViewController(forExporting: urls, asCopy: true)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onSaved: () -> Void

        init(onSaved: @escaping () -> Void) { self.onSaved = onSaved }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            onSaved()
        }
    }
}
