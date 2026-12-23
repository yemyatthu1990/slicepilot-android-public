import SliceKit
import SwiftUI
import WebKit

/// The accounts Cults3D can sign in with besides its own password.
enum CultsProvider: String, Identifiable {
    case google, apple

    var id: String { rawValue }
}

/// Signs in to Cults3D with Google or Apple (Android `CultsGoogleSignIn.kt`, which has only Google).
/// Cults runs that sign-in on its own site and hands the app nothing (no redirect to an app, no token),
/// so `ASWebAuthenticationSession` would keep the session to itself: it has to happen in a web view,
/// whose cookies are the session. Cults' pages on either side of the provider's are covered with a
/// spinner, unless one needs the user: the human check, or the last step of a new account. The title is
/// always the host on screen, so it is clear who is asking for a password; the app reads nothing from
/// these pages.
struct CultsSocialSignIn: View {
    let provider: CultsProvider
    let onSignedIn: () -> Void
    let onBack: () -> Void

    @Environment(\.appColorScheme) private var colors
    @StateObject private var page = CultsSocialPage()

    var body: some View {
        VStack(spacing: 0) {
            WebTopBar(title: page.host, onBack: onBack)
            if let error = page.error { WebNote(text: error, failed: true) }
            ZStack {
                if let view = page.view { WebViewHost(view: view) }
                if page.covered {
                    colors.background
                    ProgressView()
                }
            }
        }
        .background(colors.background)
        .task { await page.start(provider, onSignedIn: onSignedIn) }
        .onDisappear { page.stop() }
    }
}

@MainActor
private final class CultsSocialPage: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate {
    @Published private(set) var host = "cults3d.com"
    @Published private(set) var covered = true
    @Published private(set) var error: String?

    /// Nil until the blocking rules are ready.
    @Published private(set) var view: WKWebView?

    private var provider = CultsProvider.google
    private var onSignedIn: (() -> Void)?
    /// Set once another site's page is on screen: from then on Cults' pages mean the way back.
    private var left = false
    private var homeStopped = false
    private var pages = 0

    func start(_ provider: CultsProvider, onSignedIn: @escaping () -> Void) async {
        guard self.onSignedIn == nil else { return }
        self.provider = provider
        self.onSignedIn = onSignedIn
        let config = WKWebViewConfiguration()
        await CultsWeb.blockExtras(in: config.userContentController)
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = self
        view.uiDelegate = self
        self.view = view
        view.load(URLRequest(url: CultsWeb.logInChoiceURL))
    }

    func stop() {
        onSignedIn = nil
        view?.stopLoading()
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        pages += 1
        error = nil
        host = webView.url?.host ?? ""
        covered = Cults3dAPI.isCultsUrl(webView.url)
        if covered { Task { await onCultsPage(webView) } } else { left = true }
    }

    /// What the Cults page that just appeared calls for.
    private func onCultsPage(_ view: WKWebView) async {
        let page = pages
        let began = Date()
        // Signed in, Cults opens its home page, whose videos and scripts would hold the answer up.
        let stopped = left && !homeStopped
            && view.url?.path.range(of: "^/?([a-z]{2}/?)?$", options: .regularExpression) != nil
        if stopped {
            homeStopped = true
            view.stopLoading()
        }
        Task {
            try? await Task.sleep(for: .seconds(20))
            if page == pages { covered = false }
        }
        let answer = try? await view.callAsyncJavaScript(
            left ? Self.askSession : Self.pressButton,
            arguments: left ? [:] : ["provider": provider.rawValue],
            in: nil,
            contentWorld: .defaultClient
        ) as? String
        // Moved on to another page, which gets its own call.
        guard page == pages else { return }
        switch answer {
        case "in":
            NSLog("[CultsWeb] back from \(provider.rawValue), signed in after \(Int(Date().timeIntervalSince(began) * 1000)) ms")
            await CultsWeb.keepSession()
            onSignedIn?()
            onSignedIn = nil
        case "show":
            // The user is about to see a page that was stopped half-way.
            if stopped { view.reload() } else { covered = false }
        default:
            break
        }
    }

    /// Asks Cults whether the account is signed in now; if not, the page still wants something from the user.
    private static let askSession =
        "try{return(await fetch('/en/orders',{redirect:'manual'})).status===200?'in':'show'}catch(e){return'show'}"

    /// Presses the provider's button on Cults' log-in page; without one, the account may already be signed in.
    private static let pressButton =
        "if(document.readyState==='loading')await new Promise(r=>document.addEventListener('DOMContentLoaded',r));"
            + "const f=document.querySelector('form[action=\"/users/auth/'+provider+'\"]');"
            + "if(f){f.submit();return'left'}" + askSession

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        guard !WebFileSaver.isInterruption(error) else { return }
        covered = false
        self.error = error.localizedDescription
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        action.targetFrame?.isMainFrame != true || action.request.url?.scheme == "https" ? .allow : .cancel
    }

    func webView(
        _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
        for action: WKNavigationAction, windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        openOutside(action.request.url)
        return nil
    }
}

/// A Cults page the user has to see (Android `Cults3dWebScreen`): a paid creation, whose file the page
/// hands out once it is bought, or with `onCheckPassed` the human check, which is over as soon as Cults
/// shows a page of its own.
struct CultsPageScreen: View {
    let title: String
    let url: URL
    var error: String?
    var onFile: (URL) -> Void = { _ in }
    var onCheckPassed: (() -> Void)?
    let onBack: () -> Void

    @Environment(\.appColorScheme) private var colors
    @StateObject private var page = CultsPage()

    var body: some View {
        VStack(spacing: 0) {
            WebTopBar(title: title, onBack: { if let view = page.view, view.canGoBack { view.goBack() } else { onBack() } }, onClose: onBack)
            if let percent = page.downloading {
                ProgressView(value: Double(percent), total: 100).tint(colors.primary)
                WebNote(text: String(localized: "Downloading \(percent)%"))
            } else if let failure = page.error ?? error {
                WebNote(text: failure, failed: true)
            } else if onCheckPassed != nil {
                WebNote(text: String(localized: "Cults3D wants to check that you're human. Once that's done, SlicePilot carries on by itself."))
            } else {
                WebNote(text: String(localized: "Sign in to Cults if asked, then tap Download on the page. The model opens in SlicePilot."))
            }
            if let view = page.view { WebViewHost(view: view) } else { Spacer() }
        }
        .background(colors.background)
        .task { await page.run(url, onFile: onFile, onCheckPassed: onCheckPassed) }
    }
}

extension View {
    /// Shows Cults3D's human check over this view while something waits for it.
    func cultsCheck(_ browser: ModelBrowser, active: Bool = true) -> some View {
        fullScreenCover(isPresented: Binding(
            get: { active && browser.state.cultsNeedsCheck },
            set: { if !$0 { browser.cultsCheckCancelled() } }
        )) {
            CultsPageScreen(
                title: ModelSource.cults3d.label,
                url: CultsWeb.ordersURL,
                onCheckPassed: { browser.cultsCheckPassed() },
                onBack: { browser.cultsCheckCancelled() }
            )
        }
    }
}

@MainActor
private final class CultsPage: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate {
    @Published private(set) var downloading: Int?
    @Published private(set) var error: String?

    /// Nil until the blocking rules are ready.
    @Published private(set) var view: WKWebView?

    private var onFile: ((URL) -> Void)?
    private var saver: WebFileSaver?

    /// Loads the page, then watches for the check to be over. Ends with the screen.
    func run(_ url: URL, onFile: @escaping (URL) -> Void, onCheckPassed: (() -> Void)?) async {
        guard self.onFile == nil, Cults3dAPI.isCultsUrl(url) else { return }
        self.onFile = onFile
        let config = WKWebViewConfiguration()
        // The check has no ads, and it should find the page as Cults sent it.
        if onCheckPassed == nil { await CultsWeb.blockAds(in: config.userContentController) }
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = self
        view.uiDelegate = self
        view.allowsBackForwardNavigationGestures = true
        self.view = view
        view.load(URLRequest(url: url))
        guard let onCheckPassed else { return }
        while !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(500))
            guard Cults3dAPI.isCultsUrl(view.url) else { continue }
            let ready = await withCheckedContinuation { continuation in
                view.evaluateJavaScript(CultsWeb.pageReady) { value, _ in continuation.resume(returning: value as? Bool == true) }
            }
            if ready, !Task.isCancelled { return onCheckPassed() }
        }
    }

    private func save(_ download: WKDownload) {
        let saver = WebFileSaver(target: WebFileSaver.cacheTarget, onProgress: { [weak self] percent in
            if self?.downloading != nil { self?.downloading = percent }
        }) { [weak self] result in
            self?.downloading = nil
            self?.saver = nil
            switch result {
            case .success(let file): self?.onFile?(file)
            case .failure(let failure): self?.error = failure.localizedDescription
            }
        }
        self.saver = saver
        error = nil
        downloading = 0
        saver.take(download)
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) { error = nil }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if !WebFileSaver.isInterruption(error) { self.error = error.localizedDescription }
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard action.targetFrame?.isMainFrame != false else { return .allow }
        guard let url = action.request.url, url.scheme == "https" else { return .cancel }
        if action.shouldPerformDownload { return saver == nil ? .download : .cancel }
        // A redirect or form is the site at work (a file host, a sign-in); a tapped link to elsewhere is
        // the user leaving Cults.
        if action.navigationType == .linkActivated, !Cults3dAPI.isCultsUrl(url) {
            openOutside(url)
            return .cancel
        }
        return .allow
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        guard response.isForMainFrame, WebFileSaver.isFile(response) else { return .allow }
        return saver == nil ? .download : .cancel
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) { save(download) }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) { save(download) }

    func webView(
        _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
        for action: WKNavigationAction, windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        if Cults3dAPI.isCultsUrl(action.request.url) { webView.load(action.request) } else { openOutside(action.request.url) }
        return nil
    }
}

@MainActor
private func openOutside(_ url: URL?) {
    if let url, url.scheme == "https" { UIApplication.shared.open(url) }
}

private struct WebViewHost: UIViewRepresentable {
    let view: WKWebView

    func makeUIView(context: Context) -> WKWebView { view }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

/// The bar `MakerWorldWebViewScreen` has, with a close button where "back" walks through the pages.
private struct WebTopBar: View {
    let title: String
    let onBack: () -> Void
    var onClose: (() -> Void)?

    @Environment(\.appColorScheme) private var colors

    var body: some View {
        HStack(spacing: 10) {
            Button(action: onBack) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 17, weight: .semibold))
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Back")
            Text(title)
                .font(.system(size: 16, weight: .semibold))
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
            if let onClose {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 15, weight: .semibold))
                        .frame(width: 36, height: 36)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Close")
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(colors.onSurface)
        .padding(.horizontal, Space.md)
        .padding(.vertical, 8)
        .background(colors.surface)
    }
}

private struct WebNote: View {
    let text: String
    var failed = false

    @Environment(\.appColorScheme) private var colors

    var body: some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(failed ? colors.error : colors.onSurfaceVariant)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, Space.md)
            .padding(.vertical, 8)
            .background(failed ? colors.errorContainer.opacity(0.4) : colors.surfaceVariant.opacity(0.65))
    }
}
