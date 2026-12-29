import SwiftUI
import UIKit

//  `android/app/src/main/java/world/yemyat/slicepilot/ui/PhotoGallery.kt` — a model's photos: the
//  carousel on its page, one photo over the whole screen, and the overview of them all.
//
//  Kotlin pages with `HorizontalPager` and zooms with its own `PhotoZoom.kt`. Here both are UIKit's:
//  of two `UIScrollView`s, one inside the other, it already knows which one a finger moves.

/// Photos to look at full screen: on the one at `page`, or as a page of them all.
struct PhotoGalleryRequest: Identifiable {
    let id = UUID()
    let photos: [String]
    let page: Int
    var overview = false
}

extension View {
    /// Shows the photos of `request` over everything. `onPage` is told which one is being looked at.
    func photoGallery(
        _ request: Binding<PhotoGalleryRequest?>,
        onPage: @escaping (Int) -> Void = { _ in }
    ) -> some View {
        fullScreenCover(item: request) { shown in
            PhotoGallery(request: shown, onPage: onPage) { request.show(nil) }
        }
    }
}

extension Binding where Value == PhotoGalleryRequest? {
    /// Without the slide up from the bottom: the gallery fades in and out by itself.
    @MainActor func show(_ request: PhotoGalleryRequest?) {
        withTransaction(\.disablesAnimations, true) { wrappedValue = request }
    }
}

/// `PhotoCarousel` — a model's photos on its own page: one large, a strip of the others below. A tap
/// opens it full screen, the counter opens the overview of all.
struct PhotoCarousel: View {
    let photos: [String]
    @Binding var page: Int
    /// `nil` for the height of a 4:3 photo.
    let height: CGFloat?
    let onOpen: (_ page: Int, _ overview: Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            TabView(selection: $page) {
                ForEach(Array(photos.enumerated()), id: \.offset) { index, photo in
                    Button { onOpen(index, false) } label: {
                        RemoteImage(url: photo, maxDimPx: PhotoSize.page)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Photo \(index + 1) of \(photos.count)")
                    .tag(index)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .modifier(CarouselHeight(height: height))
            .clipShape(RoundedRectangle(cornerRadius: Radius.md, style: .circular))
            .overlay(alignment: .bottomTrailing) {
                if photos.count > 1 { counter }
            }
            if photos.count > 1 { strip }
        }
    }

    private var counter: some View {
        Button { onOpen(page, true) } label: {
            HStack(spacing: 6) {
                Image(systemName: "square.grid.2x2.fill")
                    .font(.system(size: 12))
                Text(verbatim: "\(page + 1)/\(photos.count)")
                    .font(.system(size: 13, weight: .semibold).monospacedDigit())
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.black.opacity(0.6), in: Capsule())
            .padding(8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("All photos")
    }

    private var strip: some View {
        ScrollViewReader { scroller in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 8) {
                    ForEach(Array(photos.enumerated()), id: \.offset) { index, photo in
                        PhotoTile(photo: photo, index: index, count: photos.count, current: index == page, corner: 12) {
                            withAnimation { page = index }
                        }
                        .frame(width: 90)
                    }
                }
            }
            .frame(height: 90)
            .onAppear { scroller.scrollTo(page) }
            .onChange(of: page) { withAnimation { scroller.scrollTo(page) } }
        }
    }
}

private struct CarouselHeight: ViewModifier {
    let height: CGFloat?

    func body(content: Content) -> some View {
        if let height {
            content.frame(height: height)
        } else {
            content.aspectRatio(4.0 / 3.0, contentMode: .fit)
        }
    }
}

/// One of several photos, square, ringed if it is the `current` one.
private struct PhotoTile: View {
    let photo: String
    let index: Int
    let count: Int
    let current: Bool
    let corner: CGFloat
    var background: Color?
    let onTap: () -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: corner, style: .circular)
        Button(action: onTap) {
            RemoteImage(url: photo, maxDimPx: PhotoSize.tile, background: background)
                .aspectRatio(1, contentMode: .fit)
                .clipShape(shape)
                .overlay {
                    if current { shape.strokeBorder(Color.BrandCyan, lineWidth: 2) }
                }
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Photo \(index + 1) of \(count)")
        .accessibilityAddTraits(current ? .isSelected : [])
    }
}

// MARK: - Full screen

/// `PhotoGallery` — photos over the whole screen, on black: one at a time to page through and zoom
/// into, or all of them as tiles. Back goes from a photo to the tiles it was picked from, and from
/// anywhere else to the page underneath.
private struct PhotoGallery: View {
    let request: PhotoGalleryRequest
    let onPage: (Int) -> Void
    let onClose: () -> Void

    @State private var page: Int
    @State private var overview: Bool
    @State private var viewing: Bool
    @State private var shown = false
    /// Where the photo that is looked at grows out of and shrinks back to: its tile. Kept up to date
    /// all along, because a view goes away the way it was last drawn.
    @State private var tile = UnitPoint.center
    @State private var tiles = TilePlaces()

    init(request: PhotoGalleryRequest, onPage: @escaping (Int) -> Void, onClose: @escaping () -> Void) {
        self.request = request
        self.onPage = onPage
        self.onClose = onClose
        _page = State(initialValue: min(max(request.page, 0), request.photos.count - 1))
        _overview = State(initialValue: request.overview)
        _viewing = State(initialValue: !request.overview)
    }

    var body: some View {
        ZStack {
            if overview {
                PhotoOverview(
                    photos: request.photos,
                    current: page,
                    onPlaced: { index, place in
                        tiles.places[index] = place
                        if viewing && index == page { tile = place ?? .center }
                    },
                    onPick: { picked in
                        page = picked
                        tile = tiles.places[picked] ?? .center
                        withAnimation(.easeOut(duration: 0.22)) { viewing = true }
                    },
                    onClose: close
                )
                // Behind a photo, the tiles are not there for VoiceOver.
                .accessibilityHidden(viewing)
            }
            if viewing {
                PhotoViewer(
                    photos: request.photos,
                    page: $page,
                    fromOverview: overview,
                    onOverview: {
                        overview = true
                        withAnimation(.easeOut(duration: 0.22)) { viewing = false }
                    },
                    onBack: back
                )
                .transition(.scale(scale: 0.3, anchor: tile).combined(with: .opacity))
            }
        }
        .coordinateSpace(.named(TilePlaces.screen))
        .opacity(shown ? 1 : 0)
        .onAppear { withAnimation(.easeOut(duration: 0.2)) { shown = true } }
        .onChange(of: page) {
            tile = tiles.places[page] ?? .center
            onPage(page)
        }
        .accessibilityAction(.escape, back)
        .presentationBackground(.clear)
        .preferredColorScheme(.dark)
    }

    private func back() {
        if viewing && overview {
            withAnimation(.easeOut(duration: 0.22)) { viewing = false }
        } else {
            close()
        }
    }

    private func close() {
        withAnimation(.easeOut(duration: 0.2)) { shown = false } completion: { onClose() }
    }
}

/// Where the tiles are now, as parts of the screen. Not observed: scrolling changes it all the time.
@MainActor private final class TilePlaces {
    nonisolated static let screen = "photos"
    var places: [Int: UnitPoint] = [:]
}

/// The bar over the photo and over the tiles: out on the left, where you are, and all photos.
private struct PhotoBar: View {
    let title: String
    var back = false
    let onBack: () -> Void
    var onOverview: (() -> Void)?

    var body: some View {
        HStack(spacing: 0) {
            Button(action: onBack) { icon(back ? "chevron.left" : "xmark") }
                .accessibilityLabel(back ? "Back" : "Close")
            Text(verbatim: title)
                .font(.system(size: 16, weight: .semibold).monospacedDigit())
                .frame(maxWidth: .infinity)
                // The photo behind can be touched there.
                .allowsHitTesting(false)
            if let onOverview {
                Button(action: onOverview) { icon("square.grid.2x2") }
                    .accessibilityLabel("All photos")
            } else {
                Color.clear.frame(width: 48, height: 48).allowsHitTesting(false)
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white)
        .padding(.horizontal, 4)
        .background {
            // Dark enough for white signs on a white photo, and on below them so that it ends softly.
            LinearGradient(
                stops: [
                    .init(color: .black.opacity(0.65), location: 0),
                    .init(color: .black.opacity(0.5), location: 0.7),
                    .init(color: .clear, location: 1),
                ],
                startPoint: .top, endPoint: .bottom
            )
            .padding(.bottom, -24)
            .ignoresSafeArea()
            .allowsHitTesting(false)
        }
    }

    private func icon(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 18, weight: .semibold))
            .frame(width: 48, height: 48)
            .contentShape(Rectangle())
    }
}

private struct PhotoOverview: View {
    let photos: [String]
    let current: Int
    /// Told where each tile is, as a part of the screen, and that it is gone.
    let onPlaced: (Int, UnitPoint?) -> Void
    let onPick: (Int) -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            PhotoBar(title: String(localized: "All photos"), onBack: onClose)
            GeometryReader { proxy in
                let columns = AdaptiveLayout.photoGridColumns(for: proxy.size.width) + 1
                ScrollViewReader { scroller in
                    ScrollView {
                        LazyVGrid(
                            columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: columns),
                            spacing: 4
                        ) {
                            ForEach(Array(photos.enumerated()), id: \.offset) { index, photo in
                                PhotoTile(
                                    photo: photo, index: index, count: photos.count, current: index == current,
                                    corner: 6, background: .white.opacity(0.08)
                                ) { onPick(index) }
                                .onGeometryChange(for: UnitPoint.self) { tile in
                                    guard let screen = tile.bounds(of: .named(TilePlaces.screen)) else { return .center }
                                    return UnitPoint(
                                        x: (tile.size.width / 2 - screen.minX) / screen.width,
                                        y: (tile.size.height / 2 - screen.minY) / screen.height
                                    )
                                } action: { onPlaced(index, $0) }
                                .onDisappear { onPlaced(index, nil) }
                            }
                        }
                        .padding(4)
                    }
                    // The photo that was being looked at.
                    .onAppear { scroller.scrollTo(current, anchor: .center) }
                    .onChange(of: current) { scroller.scrollTo(current) }
                }
            }
        }
        .background(Color.black.ignoresSafeArea())
    }
}

/// `PhotoPager` — one photo at a time. A tap clears the bar away; pulling the photo down leaves it.
private struct PhotoViewer: View {
    let photos: [String]
    @Binding var page: Int
    let fromOverview: Bool
    let onOverview: () -> Void
    let onBack: () -> Void

    @State private var bar = true
    /// The photo most of which shows. `page` follows once it has come to rest.
    @State private var nearest: Int?
    /// How far the photo is pulled down, as a part of the screen.
    @State private var pulled: CGFloat = 0

    var body: some View {
        let showsBar = bar && pulled == 0
        ZStack(alignment: .top) {
            Color.black
                .opacity(1 - min(pulled * 1.6, 0.8))
                .ignoresSafeArea()
            PhotoPages(
                photos: photos, page: $page, nearest: $nearest, pulled: $pulled,
                onTap: { bar.toggle() }, onLeave: onBack
            )
            .ignoresSafeArea()
            PhotoBar(
                title: photos.count > 1 ? "\((nearest ?? page) + 1) / \(photos.count)" : "",
                back: fromOverview,
                onBack: { catchUp(); onBack() },
                onOverview: photos.count > 1 ? { catchUp(); onOverview() } : nil
            )
            .opacity(showsBar ? 1 : 0)
            .animation(.easeInOut(duration: 0.2), value: showsBar)
        }
    }

    /// Left while a photo was still on its way in, it is the one to go on from.
    private func catchUp() {
        if let nearest { page = nearest }
    }
}

/// The pages of `PhotoViewer`, and the pull that closes it.
private struct PhotoPages: UIViewRepresentable {
    let photos: [String]
    @Binding var page: Int
    @Binding var nearest: Int?
    @Binding var pulled: CGFloat
    let onTap: () -> Void
    let onLeave: () -> Void

    func makeUIView(context: Context) -> PhotoRow { PhotoRow(self) }

    func updateUIView(_ row: PhotoRow, context: Context) { row.parent = self }
}

/// The photos side by side. Only the one looked at and the ones beside it are really there; those are
/// fetched meanwhile. Not a `UIPageViewController`: it gets the next photo ready once a swipe has begun,
/// and a quick one on a busy phone was over by then and did nothing.
private final class PhotoRow: UIView, UIScrollViewDelegate, UIGestureRecognizerDelegate {
    /// Between two photos.
    private static let gap: CGFloat = 16

    var parent: PhotoPages
    private let scroll = UIScrollView()
    private let pull = UIPanGestureRecognizer()
    private var photos: [Int: PhotoPage] = [:]
    /// The photo most of which shows.
    private var nearest: Int
    /// What they are laid out for.
    private var screen = CGSize.zero

    init(_ parent: PhotoPages) {
        self.parent = parent
        nearest = parent.page
        super.init(frame: .zero)
        scroll.delegate = self
        scroll.isPagingEnabled = true
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.showsHorizontalScrollIndicator = false
        scroll.showsVerticalScrollIndicator = false
        scroll.panGestureRecognizer.require(toFail: pull)
        addSubview(scroll)
        pull.maximumNumberOfTouches = 1
        pull.delegate = self
        pull.addTarget(self, action: #selector(pulling))
        addGestureRecognizer(pull)
        place()
        settle()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not from a storyboard") }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard bounds.size != screen else { return }
        // These move the row as well, which is no swipe: `screen` is what tells, so it comes last.
        let step = bounds.width + Self.gap
        scroll.frame = CGRect(x: 0, y: 0, width: step, height: bounds.height)
        scroll.contentSize = CGSize(width: step * CGFloat(parent.photos.count), height: bounds.height)
        scroll.contentOffset.x = step * CGFloat(nearest)
        screen = bounds.size
        place()
    }

    /// The nearest photo and the ones beside it where they belong, and no others.
    private func place() {
        for (page, photo) in photos where abs(page - nearest) > 1 {
            photo.removeFromSuperview()
            photos[page] = nil
        }
        for page in [nearest, nearest + 1, nearest - 1] where parent.photos.indices.contains(page) {
            let photo = photos[page] ?? PhotoPage(
                photo: parent.photos[page],
                label: String(localized: "Photo \(page + 1) of \(parent.photos.count)"),
                pull: pull, onTap: { [weak self] in self?.parent.onTap() }
            )
            photos[page] = photo
            photo.frame = CGRect(
                x: (screen.width + Self.gap) * CGFloat(page), y: 0, width: screen.width, height: screen.height
            )
            if photo.superview == nil { scroll.addSubview(photo) }
        }
    }

    // MARK: Paging

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard screen == bounds.size, screen.width > 0 else { return }
        let page = Int((scroll.contentOffset.x / scroll.bounds.width).rounded())
        guard page != nearest, parent.photos.indices.contains(page) else { return }
        nearest = page
        parent.nearest = page
        place()
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if !decelerate { settle() }
    }

    func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) { settle() }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) { settle() }

    /// Come to rest on a photo.
    private func settle() {
        for (page, photo) in photos { photo.lookedAt = page == nearest }
        if parent.page != nearest { parent.page = nearest }
    }

    // MARK: Pulling

    /// Only straight down, and only while one photo shows, all of it: anything else pages or moves it.
    override func gestureRecognizerShouldBegin(_ gesture: UIGestureRecognizer) -> Bool {
        guard gesture === pull else { return super.gestureRecognizerShouldBegin(gesture) }
        let speed = pull.velocity(in: self)
        let between = abs(scroll.contentOffset.x - scroll.bounds.width * CGFloat(nearest)) > 1
        return speed.y > abs(speed.x) && !between && photos[nearest]?.zoomed == false
    }

    @objc private func pulling() {
        guard screen.height > 0, let photo = photos[nearest] else { return }
        let moved = pull.translation(in: self)
        let down = max(0, moved.y)
        switch pull.state {
        case .changed:
            photo.pull(x: moved.x, y: down, scale: 1 - 0.3 * min(down / screen.height, 1))
            parent.pulled = down / screen.height
        case .ended where down > 120 || (down > 0 && pull.velocity(in: self).y > 900):
            parent.onLeave()
        case .ended, .cancelled, .failed:
            UIView.animate(withDuration: 0.18) { photo.pull(x: 0, y: 0, scale: 1) }
            withAnimation(.easeOut(duration: 0.18)) { parent.pulled = 0 }
        default:
            break
        }
    }
}

/// `PhotoPage` — one photo, all of it, to pinch or double tap into. It shows the copy that is already
/// here at once, then the one for this screen, and once it is drawn bigger than that, the sharpest
/// there is.
private final class PhotoPage: UIView, UIScrollViewDelegate {
    /// How much bigger than fitting the screen a photo can be made.
    private static let maxZoom: CGFloat = 5

    private let photo: String
    private let onTap: () -> Void
    private let scroll = UIScrollView()
    private let picture = UIImageView()
    /// While there is no picture: that it is on its way, or the offer to try again.
    private var notice: UIView?
    /// The photo as it fits the screen, and that screen.
    private var fitted = CGSize.zero
    private var screen = CGSize.zero
    /// The copy for this screen didn't come. A smaller one may show all the same.
    private var failed = false
    /// The biggest copy asked for so far.
    private var asked = PhotoSize.page
    private var loading: Task<Void, Never>?
    private var sharpening: Task<Void, Never>?

    var zoomed: Bool { scroll.zoomScale > 1.01 }

    /// Whether it is the one on the screen, and at rest there.
    var lookedAt = false {
        didSet {
            guard lookedAt != oldValue else { return }
            sharpening?.cancel()
            guard lookedAt else { return leave() }
            // Fetched ahead at a moment without a network.
            if failed { load() }
            sharpen()
        }
    }

    init(photo: String, label: String, pull: UIGestureRecognizer, onTap: @escaping () -> Void) {
        self.photo = photo
        self.onTap = onTap
        super.init(frame: .zero)
        picture.isAccessibilityElement = true
        picture.accessibilityTraits = .image
        picture.accessibilityLabel = label
        scroll.delegate = self
        scroll.maximumZoomScale = Self.maxZoom
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.showsHorizontalScrollIndicator = false
        scroll.showsVerticalScrollIndicator = false
        scroll.panGestureRecognizer.require(toFail: pull)
        scroll.addSubview(picture)
        scroll.translatesAutoresizingMaskIntoConstraints = false
        addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.topAnchor.constraint(equalTo: topAnchor),
            scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: trailingAnchor),
        ])
        let twice = UITapGestureRecognizer(target: self, action: #selector(tappedTwice))
        twice.numberOfTapsRequired = 2
        let once = UITapGestureRecognizer(target: self, action: #selector(tappedOnce))
        once.require(toFail: twice)
        addGestureRecognizer(twice)
        addGestureRecognizer(once)
        load()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("not from a storyboard") }

    deinit {
        loading?.cancel()
        sharpening?.cancel()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        fit()
    }

    /// Another photo is looked at now.
    private func leave() {
        scroll.zoomScale = 1
        guard asked > PhotoSize.page else { return }
        // The sharpest copy can take 38 MB, too much to hold for a photo that isn't looked at.
        asked = PhotoSize.page
        sharpening = Task { [weak self, photo] in
            let copy = await RemoteImageEngine.shared.load(photo, maxDim: PhotoSize.page)
            if let copy, !Task.isCancelled { self?.picture.image = copy }
        }
    }

    /// Pulled away from its place, by a finger that may let go of it.
    func pull(x: CGFloat, y: CGFloat, scale: CGFloat) {
        for view in [scroll, notice] {
            view?.transform = CGAffineTransform(translationX: x, y: y).scaledBy(x: scale, y: scale)
        }
    }

    // MARK: The copies

    private func load() {
        failed = false
        let engine = RemoteImageEngine.shared
        show(engine.peekAny(photo))
        if picture.image == nil {
            var waiting = UIContentUnavailableConfiguration.loading()
            waiting.text = nil
            put(waiting)
        }
        loading = Task { [weak self, photo] in
            if self?.picture.image == nil { self?.show(await engine.loadSmaller(photo)) }
            let copy = await engine.load(photo, maxDim: PhotoSize.page)
            guard !Task.isCancelled else { return }
            self?.show(copy)
            self?.failed = copy == nil
            if self?.picture.image == nil { self?.offerRetry() }
        }
    }

    private func offerRetry() {
        var retry = UIContentUnavailableConfiguration.empty()
        retry.image = UIImage(systemName: "photo.badge.exclamationmark")
        retry.button = .plain()
        retry.button.title = String(localized: "Try again")
        retry.button.baseForegroundColor = .white
        retry.buttonProperties.primaryAction = UIAction { [weak self] _ in self?.load() }
        put(retry)
    }

    private func put(_ configuration: UIContentUnavailableConfiguration?) {
        notice?.removeFromSuperview()
        notice = configuration.map { UIContentUnavailableView(configuration: $0) }
        guard let notice else { return }
        notice.frame = bounds
        notice.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(notice)
    }

    /// Once the photo is drawn bigger than the copy it has.
    private func sharpen() {
        let edge = max(fitted.width, fitted.height) * scroll.zoomScale * traitCollection.displayScale
        let wanted = PhotoSize.forEdge(edge)
        guard lookedAt, wanted > asked else { return }
        asked = wanted
        sharpening?.cancel()
        sharpening = Task { [weak self, photo] in
            // Not for every size a pinch passes through.
            try? await Task.sleep(for: .milliseconds(150))
            guard !Task.isCancelled else { return }
            let copy = await RemoteImageEngine.shared.load(photo, maxDim: wanted)
            guard !Task.isCancelled else { return }
            self?.show(copy)
            // Without a network just now: asked for again at the next pinch.
            if copy == nil { self?.asked = PhotoSize.page }
        }
    }

    private func show(_ copy: UIImage?) {
        guard let copy, copy.size.width > (picture.image?.size.width ?? 0) else { return }
        picture.image = copy
        put(nil)
        fit()
    }

    // MARK: Zoom

    /// All of the photo on the screen. When that is turned, what was in the middle stays there.
    private func fit() {
        let box = scroll.bounds.size
        guard let size = picture.image?.size, size.width > 0, size.height > 0, box.width > 0, box.height > 0,
              fitted == .zero || box != screen
        else { return }
        let zoom = scroll.zoomScale
        let middle = CGPoint(
            x: (scroll.contentOffset.x + screen.width / 2) / max(scroll.contentSize.width, 1),
            y: (scroll.contentOffset.y + screen.height / 2) / max(scroll.contentSize.height, 1)
        )
        let ratio = min(box.width / size.width, box.height / size.height)
        fitted = CGSize(width: size.width * ratio, height: size.height * ratio)
        screen = box
        scroll.zoomScale = 1
        picture.frame = CGRect(origin: .zero, size: fitted)
        scroll.contentSize = fitted
        scroll.zoomScale = zoom
        centre()
        if zoom > 1 {
            let room = scroll.contentSize
            scroll.contentOffset = CGPoint(
                x: room.width > box.width ? min(max(middle.x * room.width - box.width / 2, 0), room.width - box.width) : -scroll.contentInset.left,
                y: room.height > box.height ? min(max(middle.y * room.height - box.height / 2, 0), room.height - box.height) : -scroll.contentInset.top
            )
        }
        sharpen()
    }

    /// In the middle, whichever way there is room left.
    private func centre() {
        let x = max(0, (scroll.bounds.width - scroll.contentSize.width) / 2)
        let y = max(0, (scroll.bounds.height - scroll.contentSize.height) / 2)
        scroll.contentInset = UIEdgeInsets(top: y, left: x, bottom: y, right: x)
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { picture }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        centre()
        sharpen()
    }

    @objc private func tappedOnce() { onTap() }

    /// In on that spot, far enough to fill the screen where that is not too much; or back out.
    @objc private func tappedTwice(_ tap: UITapGestureRecognizer) {
        guard fitted != .zero else { return }
        guard !zoomed else { return scroll.setZoomScale(1, animated: true) }
        let zoom = min(max(screen.width / fitted.width, screen.height / fitted.height, 2), 3)
        let spot = tap.location(in: picture)
        let part = CGSize(width: screen.width / zoom, height: screen.height / zoom)
        scroll.zoom(
            to: CGRect(x: spot.x - part.width / 2, y: spot.y - part.height / 2, width: part.width, height: part.height),
            animated: true
        )
    }
}
