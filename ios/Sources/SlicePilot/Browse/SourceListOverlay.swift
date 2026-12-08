import SwiftUI
import SliceKit

//  `android/app/src/main/java/world/yemyat/slicepilot/ui/BrowseScreen.kt:399 SourceListOverlay` —
//  a source's full list, pushed over the tab when "See more" is tapped.
//
//  Kotlin's rules, ported in order: a fixed two-column grid (not `Adaptive`, so a card's aspect
//  ratio is the same on a phone and a tablet), 12-pt gutters, `Space.md` content padding, the same
//  `ModelCard` the feed uses, and infinite scroll — "near the grid's end, fetch the next page":
//
//      if (section.hasMore && !section.loadingMore && !section.loading &&
//          info.totalItemsCount > 0 && lastVisible >= info.totalItemsCount - 4) onLoadMore()
//
//  SwiftUI has no `snapshotFlow` over a grid's layout, so the same rule is expressed the way the
//  platform does it: the last four cells each carry an `onAppear` that asks for the next page. The
//  conditions are copied verbatim, because they are what stops the app refetching on every scroll
//  tick — which is what `section.loadingMore` exists for.

/// A source's full list, pushed over the tab.
struct SourceListOverlay: View {
    let section: SourceSection
    let onBack: () -> Void
    var favoritedListings: Set<String> = []
    var onLoadMore: () -> Void = {}
    let onOpen: (ModelListing) -> Void

    @Environment(\.appColorScheme) private var colors

    var body: some View {
        NavigationStack {
            GeometryReader { proxy in
                let spec = AdaptiveLayout.feedSpec(for: proxy.size.width)
                let gridColumns = Array(
                    repeating: GridItem(.flexible(), spacing: spec.cardSpacing),
                    count: spec.columns
                )
                ScrollView {
                    LazyVGrid(columns: gridColumns, spacing: spec.cardSpacing) {
                        ForEach(section.results) { listing in
                            ModelCard(
                                item: listing,
                                favorited: favoritedListings.contains(listing.key),
                                onClick: { onOpen(listing) }
                            )
                            .onAppear { nearEnd(listing) }
                        }
                        // Compose's footer cell, spanning the whole row: the page currently in flight.
                        if section.loadingMore {
                            HStack(spacing: Space.sm) {
                                WavyDots(dotSize: 6, waveHeight: 3)
                                Text("Loading more…")
                                    .styled(Typography.bodySmall)
                                    .foregroundStyle(colors.onSurfaceVariant)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(20)
                            .gridCellColumns(spec.columns)
                        }
                    }
                    .padding(.horizontal, spec.horizontalPadding)
                    .padding(.vertical, Space.md)
                    .frame(maxWidth: spec.maxContentWidth)
                    .frame(maxWidth: .infinity)
                }
                .background(colors.background)
            }
            .navigationTitle(section.source.label)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button(action: onBack) {
                        Image(systemName: "chevron.left")
                    }
                    .accessibilityLabel("Back")
                }
            }
        }
    }

    /// The infinite-scroll trigger, evaluated per cell the way Compose evaluates it per visible
    /// item: only the tail of the list can ask, and only when a page is actually available.
    private func nearEnd(_ listing: ModelListing) {
        guard section.hasMore, !section.loadingMore, !section.loading else { return }
        guard let index = section.results.firstIndex(of: listing) else { return }
        if index >= section.results.count - 4 {
            onLoadMore()
        }
    }
}
