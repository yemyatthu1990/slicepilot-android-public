import SwiftUI
import SliceKit

// MARK: - DownloadProgressBanner (BrowseScreen.kt:1950)

/// "App-wide top banner shown while a model file is downloading, so users understand why download
/// buttons are disabled while browsing elsewhere" (`MainActivity.kt`'s comment on the slot).
///
/// Compose draws it as a `primaryContainer` `Surface` with the file name inline and a 6-pt bar
/// under it; the bar's track colour (`surfaceVariant`) is what makes the filled part read as
/// progress rather than as a filled track, so the port keeps both colours.
struct DownloadProgressBanner: View {
    let name: String
    let progress: Int

    @Environment(\.appColorScheme) private var colors

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "arrow.down.circle")
                    .font(.system(size: 13))
                    .foregroundStyle(colors.onPrimaryContainer)
                    .accessibilityLabel("Downloading")
                Text("Downloading")
                    .styled(Typography.bodySmall)
                    .foregroundStyle(colors.onPrimaryContainer)
                Text(name)
                    .styled(Typography.bodySmall)
                    .foregroundStyle(colors.onPrimaryContainer)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text("\(progress)%")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(colors.onPrimaryContainer)
            }
            ProgressView(value: Double(progress), total: 100)
                .tint(colors.primary)
                .frame(height: 6)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(
            colors.primaryContainer,
            in: RoundedRectangle(cornerRadius: SpiritedShapes.medium, style: .circular)
        )
    }
}
