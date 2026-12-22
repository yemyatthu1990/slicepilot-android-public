import SwiftUI
import UIKit

/// Home -> gear (`ui/AppSettingsSheet.kt`): theme and app language.
///
/// Language differs from Android on purpose. iOS keeps an app's language in the system Settings app
/// ("SlicePilot -> Language", listed from `CFBundleLocalizations`) and relaunches the app in it; an
/// app cannot switch its own bundle language while running, nor restart itself. So the row shows
/// the language in use and opens that Settings page instead of a picker that could not apply.
struct AppSettingsSheet: View {
    @ObservedObject var vm: HomeViewModel
    var onDismiss: () -> Void = {}
    @Environment(\.appColorScheme) private var colors

    /// The localization this launch actually runs in, named in its own language ("Deutsch").
    private var currentLanguage: String {
        let code = Bundle.main.preferredLocalizations.first ?? "en"
        let name = Locale(identifier: code).localizedString(forLanguageCode: code) ?? code
        return name.prefix(1).uppercased() + name.dropFirst()
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Settings")
                    .font(.system(size: 18, weight: .bold))
                    .foregroundStyle(colors.onSurface)
                Spacer()
                Button("Done") { onDismiss() }
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(colors.primary)
                    .buttonStyle(.plain)
            }
            .padding(.horizontal, 20)
            .padding(.top, 16)
            .padding(.bottom, 10)

            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 6) {
                    BrandSectionLabel(text: String(localized: "Theme"))
                    HStack(spacing: 8) {
                        SettingChoice(label: String(localized: "Light mode"), icon: "sun.max.fill", selected: !vm.darkTheme) {
                            if vm.darkTheme { vm.toggleTheme() }
                        }
                        SettingChoice(label: String(localized: "Dark mode"), icon: "moon.fill", selected: vm.darkTheme) {
                            if !vm.darkTheme { vm.toggleTheme() }
                        }
                    }
                }

                VStack(alignment: .leading, spacing: 6) {
                    BrandSectionLabel(text: String(localized: "Language"))
                    Button {
                        if let url = URL(string: UIApplication.openSettingsURLString) {
                            UIApplication.shared.open(url)
                        }
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: "globe")
                                .font(.system(size: 14))
                                .foregroundStyle(Color.LanternGold)
                            Text(verbatim: currentLanguage)
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(colors.onSurface)
                            Spacer()
                            Image(systemName: "arrow.up.forward.app")
                                .font(.system(size: 14))
                                .foregroundStyle(colors.onSurfaceVariant)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 11)
                        .background(colors.surfaceVariant)
                        .overlay(
                            RoundedRectangle(cornerRadius: Radius.sm, style: .circular)
                                .strokeBorder(Color.LanternGold.opacity(0.18), lineWidth: 1)
                        )
                        .clipShape(RoundedRectangle(cornerRadius: Radius.sm, style: .circular))
                    }
                    .buttonStyle(.plain)
                    Text("Change it in iOS Settings → SlicePilot → Language.")
                        .font(.system(size: 12))
                        .foregroundStyle(colors.onSurfaceVariant)
                }
            }
            .padding(.horizontal, 20)
            .padding(.bottom, 20)

            Spacer(minLength: 0)
        }
        .background(colors.surface)
        .presentationDetents([.medium])
    }
}

private struct SettingChoice: View {
    let label: String
    let icon: String
    let selected: Bool
    let onClick: () -> Void
    @Environment(\.appColorScheme) private var colors

    var body: some View {
        Button(action: onClick) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 14))
                    .foregroundStyle(selected ? Color.LanternGold : colors.onSurfaceVariant)
                Text(label)
                    .font(.system(size: 14, weight: selected ? .semibold : .medium))
                    .foregroundStyle(colors.onSurface)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Spacer(minLength: 0)
                if selected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 13, weight: .bold))
                        .foregroundStyle(Color.LanternGold)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
            .frame(maxWidth: .infinity)
            .background(selected ? colors.secondaryContainer : colors.surfaceVariant)
            .overlay(
                RoundedRectangle(cornerRadius: Radius.sm, style: .circular)
                    .strokeBorder(Color.LanternGold.opacity(selected ? 0.45 : 0.18), lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: Radius.sm, style: .circular))
        }
        .buttonStyle(.plain)
    }
}
