import SliceKit
import SwiftUI
import UniformTypeIdentifiers

/// Selector row styled like `DropdownRow` that opens a searchable `PrinterProfilePickerSheet`
/// so users can choose across all bundled multi-vendor slicer profiles (Snapmaker, Bambu Lab,
/// Creality, Prusa, FlashForge, Anycubic, Elegoo, Voron, Qidi, Generic Klipper/Marlin).
struct PrinterProfileSelectorRow: View {
    @ObservedObject var setup: PrintSetupViewModel
    let label: String
    let selected: String?
    let recommended: [String]
    let allProfiles: [String]
    let enabled: Bool
    let onSelect: (String) -> Void

    @State private var open = false
    @Environment(\.appColorScheme) private var colors

    var body: some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            BrandSectionLabel(text: label)
            Button {
                if enabled { open = true }
            } label: {
                HStack(spacing: 8) {
                    Text(selected ?? String(localized: "Not set"))
                        .font(.system(size: 14))
                        .foregroundStyle(enabled ? colors.onSurface : colors.onSurfaceVariant)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(colors.onSurfaceVariant)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 12)
                .background(
                    RoundedRectangle(cornerRadius: Radius.md, style: .circular)
                        .fill(colors.surface)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: Radius.md, style: .circular)
                        .strokeBorder(colors.outline.opacity(0.6), lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
            .disabled(!enabled)
        }
        .sheet(isPresented: $open) {
            PrinterProfilePickerSheet(
                setup: setup,
                selected: selected,
                recommended: recommended,
                allProfiles: allProfiles,
                onSelect: { profile in
                    onSelect(profile)
                    open = false
                }
            )
        }
    }
}

/// Searchable modal sheet listing recommended profiles for the connected printer alongside all
/// bundled OrcaSlicer profiles.
struct PrinterProfilePickerSheet: View {
    @ObservedObject var setup: PrintSetupViewModel
    let selected: String?
    let recommended: [String]
    let allProfiles: [String]
    let onSelect: (String) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.appColorScheme) private var colors
    @State private var query = ""
    @State private var pickingFiles = false
    @State private var confirmDelete: ImportedProfiles.Item?

    private var trimmedQuery: String {
        query.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var importedPrinters: Set<String> {
        Set(setup.importedProfiles.filter { $0.kind == .printer }.map(\.name))
    }

    private var filteredImported: [ImportedProfiles.Item] {
        setup.importedProfiles.filter { matches($0.name, query: trimmedQuery) }
    }

    private var filteredRecommended: [String] {
        let imported = importedPrinters
        return recommended.filter { !imported.contains($0) && matches($0, query: trimmedQuery) }
    }

    private var filteredOther: [String] {
        let listed = Set(recommended).union(importedPrinters)
        return allProfiles.filter { !listed.contains($0) && matches($0, query: trimmedQuery) }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    importRow
                    OrcaCloudRow(setup: setup)
                }
                if !filteredImported.isEmpty {
                    Section("Imported") {
                        ForEach(filteredImported) { importedRow($0) }
                    }
                }
                let recommended = filteredRecommended
                let other = filteredOther
                if !recommended.isEmpty && !other.isEmpty {
                    Section("For this printer") {
                        ForEach(recommended, id: \.self) { profile in
                            row(profile)
                        }
                    }
                    Section("All profiles") {
                        ForEach(other, id: \.self) { profile in
                            row(profile)
                        }
                    }
                } else {
                    ForEach(other.isEmpty ? recommended : other, id: \.self) { profile in
                        row(profile)
                    }
                }
            }
            .searchable(text: $query, prompt: "Search Snapmaker, Bambu, Creality, Klipper…")
            .autocorrectionDisabled()
            .navigationTitle("Slicer printer profile")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
            }
            // OrcaSlicer's own file endings have no type iOS knows, so nothing can be filtered here.
            .fileImporter(isPresented: $pickingFiles, allowedContentTypes: [.item], allowsMultipleSelection: true) { picked in
                if case .success(let urls) = picked { setup.importProfiles(from: urls) }
            }
            .alert(
                "Delete this profile?",
                isPresented: Binding(get: { confirmDelete != nil }, set: { if !$0 { confirmDelete = nil } }),
                presenting: confirmDelete
            ) { item in
                Button("Delete", role: .destructive) { setup.deleteImportedProfile(item) }
                Button("Cancel", role: .cancel) {}
            } message: { item in
                Text(verbatim: item.name)
            }
            .alert(
                resultTitle,
                isPresented: Binding(
                    get: { setup.profileImportResult != nil },
                    set: { if !$0 { setup.profileImportResult = nil } }
                ),
                presenting: setup.profileImportResult
            ) { _ in
                Button("OK") {}
            } message: { result in
                Text(verbatim: Self.message(for: result))
            }
        }
    }

    private var importRow: some View {
        Button {
            pickingFiles = true
        } label: {
            HStack(spacing: 12) {
                Group {
                    if setup.importingProfiles {
                        ProgressView()
                    } else {
                        Image(systemName: "plus.circle.fill").foregroundStyle(colors.primary)
                    }
                }
                .frame(width: 26)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Import OrcaSlicer profiles")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(colors.primary)
                    Text("Preset files (.json) or the bundles OrcaSlicer exports")
                        .font(.system(size: 12))
                        .foregroundStyle(colors.onSurfaceVariant)
                }
            }
        }
        .disabled(setup.importingProfiles)
    }

    private func importedRow(_ item: ImportedProfiles.Item) -> some View {
        HStack(spacing: 10) {
            if item.kind == .printer {
                row(item.name)
            } else {
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: item.name)
                        .font(.system(size: 14))
                        .foregroundStyle(colors.onSurface)
                    Text(item.kind == .filament ? String(localized: "Filament") : String(localized: "Process"))
                        .font(.system(size: 12))
                        .foregroundStyle(colors.onSurfaceVariant)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            Button {
                confirmDelete = item
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 14))
                    .foregroundStyle(colors.onSurfaceVariant)
                    .frame(width: 32, height: 32)
            }
            .accessibilityLabel("Delete")
        }
        // Two buttons in one row: without a style of their own a tap would press both.
        .buttonStyle(.borderless)
    }

    private var resultTitle: String {
        setup.profileImportResult?.imported.isEmpty == false
            ? String(localized: "Profiles imported")
            : String(localized: "Nothing was imported")
    }

    /// An alert has no scrolling list, so a big bundle is shortened.
    private static func message(for result: ImportedProfiles.ImportResult) -> String {
        let limit = 8
        func shortened(_ lines: [String]) -> [String] {
            lines.count > limit ? Array(lines.prefix(limit)) + ["… (+\(lines.count - limit))"] : lines
        }
        var parts = shortened(result.imported.map(\.name))
        if !result.imported.isEmpty && !result.skipped.isEmpty {
            parts += ["", String(localized: "Left out") + ":"]
        }
        parts += shortened(result.skipped.map { left in
            let reason = switch left.reason {
            case .builtIn: String(localized: "Already included in SlicePilot")
            case .missingParent: String(localized: "Builds on “\(left.parent)”, which SlicePilot doesn’t have")
            case .unsupported: String(localized: "Not a printer, filament or process profile")
            case .unreadable: String(localized: "This file couldn’t be read")
            }
            return "\(left.name): \(reason)"
        })
        return parts.joined(separator: "\n")
    }

    @ViewBuilder
    private func row(_ profile: String) -> some View {
        Button {
            onSelect(profile)
            dismiss()
        } label: {
            HStack(spacing: 10) {
                Text(profile)
                    .font(.system(size: 14, weight: profile == selected ? .semibold : .regular))
                    .foregroundStyle(profile == selected ? colors.primary : colors.onSurface)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if profile == selected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(colors.primary)
                }
            }
        }
    }

    private func matches(_ profile: String, query: String) -> Bool {
        let tokens = query.lowercased().split(whereSeparator: { $0.isWhitespace }).map(String.init)
        let hay = profile.lowercased()
        return tokens.allSatisfy { hay.contains($0) }
    }
}
