import SwiftUI

/// Direct iOS port of `android/app/src/main/java/world/yemyat/slicepilot/ui/AdaptiveLayout.kt`.
///
/// Width size classes (measured from available container width so split-screen, Slide Over,
/// iPad mini portrait/landscape, and iPad Pro all scale cleanly):
/// - `compact`: `< 600 pt` (iPhone portrait)
/// - `medium`: `600 ..< 840 pt` (iPad mini portrait 744pt, iPad portrait 820pt, iPhone landscape)
/// - `expanded`: `>= 840 pt` (iPad mini landscape 1133pt, iPad landscape, iPad Pro)
enum WindowWidthClass: Equatable {
    case compact
    case medium
    case expanded
}

struct FeedLayoutSpec: Equatable {
    let widthClass: WindowWidthClass
    let columns: Int
    let previewLimitAll: Int
    let previewLimitSingle: Int
    let horizontalPadding: CGFloat
    let cardSpacing: CGFloat
    let maxContentWidth: CGFloat
    let inlineSearchAndChips: Bool
}

enum AdaptiveLayout {
    static let mediumBreakpoint: CGFloat = 600
    static let expandedBreakpoint: CGFloat = 840
    static let maxContentWidth: CGFloat = 1200
    static let mediumSingleColumnMaxWidth: CGFloat = 720
    static let dialogMaxWidth: CGFloat = 500

    static func widthClass(for width: CGFloat) -> WindowWidthClass {
        if width >= expandedBreakpoint { return .expanded }
        if width >= mediumBreakpoint { return .medium }
        return .compact
    }

    static func feedSpec(for width: CGFloat) -> FeedLayoutSpec {
        let cls = widthClass(for: width)
        switch cls {
        case .compact:
            return FeedLayoutSpec(
                widthClass: cls,
                columns: 2,
                previewLimitAll: 4,
                previewLimitSingle: 8,
                horizontalPadding: 20,
                cardSpacing: 12,
                maxContentWidth: maxContentWidth,
                inlineSearchAndChips: false
            )
        case .medium:
            return FeedLayoutSpec(
                widthClass: cls,
                columns: 3,
                previewLimitAll: 6,
                previewLimitSingle: 9,
                horizontalPadding: 24,
                cardSpacing: 14,
                maxContentWidth: maxContentWidth,
                inlineSearchAndChips: false
            )
        case .expanded:
            return FeedLayoutSpec(
                widthClass: cls,
                columns: 4,
                previewLimitAll: 8,
                previewLimitSingle: 12,
                horizontalPadding: 32,
                cardSpacing: 16,
                maxContentWidth: maxContentWidth,
                inlineSearchAndChips: true
            )
        }
    }

    /// True when the screen has enough horizontal width for a two-pane side-by-side layout
    /// (iPad mini landscape 1133pt, iPad Pro portrait/landscape, etc.).
    static func useTwoPane(for width: CGFloat) -> Bool {
        widthClass(for: width) == .expanded
    }

    /// Columns for Files tab list shelves (Models / G-code): 1 on phones, 2 on tablets.
    static func libraryListColumns(for width: CGFloat) -> Int {
        widthClass(for: width) == .compact ? 1 : 2
    }

    /// Columns for Photos grid: 2 on phones, 3 on medium tablets, 4 on expanded/landscape tablets.
    static func photoGridColumns(for width: CGFloat) -> Int {
        feedSpec(for: width).columns
    }
}
