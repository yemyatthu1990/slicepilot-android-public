//
//  FileSpoolsSheet.swift
//
//  Port of `android/app/src/main/java/world/yemyat/slicepilot/ui/FileSpoolsSheet.kt`.
//

import SliceKit
import SwiftUI

/// The spools a finished g-code prints from. Print opens it when the printer has other ones than the
/// file was sliced for, and then prints or not; the file's spool chips open it to pick by hand.
struct FileSpoolsSheet: View {
    let check: SpoolCheck
    let onPick: (Int, FilamentSlot) -> Void
    let onConfirm: () -> Void
    let onDismiss: () -> Void

    @Environment(\.appColorScheme) private var colors

    var body: some View {
        VStack(alignment: .leading, spacing: Space.md) {
            Text(check.printing ? String(localized: "Check the spools") : String(localized: "AMS filament map"))
                .styled(Typography.titleLarge)
                .foregroundStyle(colors.onSurface)

            ScrollView {
                VStack(alignment: .leading, spacing: Space.sm) {
                    if check.printing {
                        Text(hint)
                            .styled(Typography.bodyMedium)
                            .foregroundStyle(colors.onSurfaceVariant)
                            .fixedSize(horizontal: false, vertical: true)
                            .padding(.bottom, Space.xs)
                    }
                    ForEach(check.rows.filter(\.used), id: \.modelIndex) { row in
                        let fits = MultiColourMapping.typesCompatible(row.modelType, row.spoolType)
                        FilamentSlotRow(
                            assignment: row,
                            subtitle: fits
                                ? row.modelType
                                : String(localized: "Sliced for \(row.modelType), not \(row.spoolType)"),
                            subtitleColor: fits ? colors.onSurfaceVariant : colors.error,
                            trays: check.trays,
                            onSelectSlot: check.canPick ? { onPick(row.modelIndex, $0) } : nil
                        )
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            if check.printing {
                BrandButton(
                    text: check.canPick ? String(localized: "Print") : String(localized: "Print anyway"),
                    onClick: onConfirm,
                    role: .Primary,
                    fullWidth: true
                )
            }
            BrandButton(
                text: check.printing ? String(localized: "Cancel") : String(localized: "Done"),
                onClick: check.printing ? onDismiss : onConfirm,
                role: check.printing ? .Secondary : .Primary,
                height: ButtonSize.Medium,
                fullWidth: true
            )
        }
        .padding(Space.lg)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(colors.surface)
        .presentationDetents([.medium, .large])
    }

    private var hint: String {
        check.canPick
            ? String(localized: "The printer doesn't have the spools this file was sliced for. Choose which ones to print from.")
            : String(localized: "The printer doesn't have the spools this file was sliced for, and it can't swap them for a finished file. Put them back in, or slice the model again.")
    }
}

/// One filament of a print and the spool it draws from; its menu lists the other spools. Without
/// `onSelectSlot` it only names the slot.
struct FilamentSlotRow: View {
    let assignment: ResolvedFilamentAssignment
    let subtitle: String
    var subtitleColor: Color? = nil
    let trays: [LoadedTray]
    let onSelectSlot: ((FilamentSlot) -> Void)?

    @Environment(\.appColorScheme) private var colors

    private func label(_ slot: FilamentSlot, _ tray: LoadedTray, multiCanvas: Bool) -> String {
        let name = !tray.type.isEmpty ? tray.type : (!tray.name.isEmpty ? tray.name : String(localized: "Spool"))
        return "\(MultiColourMapping.formatSlotTag(slot, multiCanvas: multiCanvas)) · \(name)"
    }

    var body: some View {
        let slots = MultiColourMapping.availableSlots(reported: trays)
        let trayBySlot = Dictionary(
            trays.map { (FilamentSlot(canvasId: $0.canvasId, trayId: $0.trayId), $0) },
            uniquingKeysWith: { $1 }
        )
        let multiCanvas = Set(slots.map(\.canvasId)).count > 1
        let modelDot = filamentColor(assignment.modelColorHex) ?? colors.primary
        let spoolDot = filamentColor(assignment.spoolColorHex) ?? modelDot
        let slotSummary: String = {
            if onSelectSlot == nil { return String(localized: "Slot \(assignment.slot.trayId + 1)") }
            if let tray = trayBySlot[assignment.slot] { return label(assignment.slot, tray, multiCanvas: multiCanvas) }
            return String(localized: "Slot \(assignment.slot.trayId + 1) · \(assignment.spoolType)")
        }()

        HStack(spacing: 10) {
            Circle()
                .fill(modelDot)
                .frame(width: 18, height: 18)
                .overlay(Circle().strokeBorder(colors.outline.opacity(0.35), lineWidth: 1))

            VStack(alignment: .leading, spacing: 1) {
                Text("Colour \(assignment.modelIndex + 1)")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(colors.onSurface)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(subtitleColor ?? colors.onSurfaceVariant)
                    .lineLimit(2)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Image(systemName: "arrow.right")
                .font(.system(size: 13))
                .foregroundStyle(colors.onSurfaceVariant)

            if let onSelectSlot {
                Menu {
                    // An inline picker: iOS checks the current slot itself, which leaves each
                    // item's one image free for the spool's colour (Android: a dot per slot).
                    Picker(
                        "Spool for colour \(assignment.modelIndex + 1)",
                        selection: Binding(get: { assignment.slot }, set: { onSelectSlot($0) })
                    ) {
                        ForEach(slots, id: \.self) { candidate in
                            let tray = trayBySlot[candidate]
                            let text = tray.map { label(candidate, $0, multiCanvas: multiCanvas) }
                                ?? String(localized: "Slot \(candidate.trayId + 1)")
                            Group {
                                if let color = filamentColor(tray?.colorHex) {
                                    Label {
                                        Text(text)
                                    } icon: {
                                        swatchMenuImage(color)
                                    }
                                } else {
                                    Text(text)
                                }
                            }
                            .tag(candidate)
                        }
                    }
                    .pickerStyle(.inline)
                } label: {
                    slotLabel(slotSummary, dot: spoolDot)
                }
                .buttonStyle(.plain)
            } else {
                slotLabel(slotSummary, dot: nil)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(
            colors.surfaceVariant.opacity(0.45),
            in: RoundedRectangle(cornerRadius: Radius.sm, style: .circular)
        )
        .overlay(
            RoundedRectangle(cornerRadius: Radius.sm, style: .circular)
                .strokeBorder(Color.LanternGold.opacity(0.16), lineWidth: 1)
        )
    }

    private func slotLabel(_ text: String, dot: Color?) -> some View {
        HStack(spacing: 6) {
            if let dot {
                Circle()
                    .fill(dot)
                    .frame(width: 12, height: 12)
                    .overlay(Circle().strokeBorder(colors.outline.opacity(0.35), lineWidth: 1))
            }
            Text(text)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(colors.onSurface)
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(colors.surface, in: RoundedRectangle(cornerRadius: 10, style: .circular))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .circular)
                .strokeBorder(Color.LanternGold.opacity(0.25), lineWidth: 1)
        )
    }
}
