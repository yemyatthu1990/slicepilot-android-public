import SliceKit
import SwiftUI
import WebKit

/// Brings the profiles over from Orca Cloud, or signs in to it first (`OrcaCloudSignIn.kt`).
struct OrcaCloudRow: View {
    @ObservedObject var setup: PrintSetupViewModel
    @Environment(\.appColorScheme) private var colors

    var body: some View {
        HStack(spacing: 12) {
            Button {
                if setup.orcaCloudAccount == nil { setup.orcaCloudOpenSignIn() } else { setup.orcaCloudUpdate() }
            } label: {
                HStack(spacing: 12) {
                    Group {
                        if setup.orcaCloudBusy {
                            ProgressView()
                        } else {
                            Image(systemName: "icloud.and.arrow.down.fill").foregroundStyle(colors.primary)
                        }
                    }
                    .frame(width: 26)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(setup.orcaCloudAccount == nil ? "Get profiles from Orca Cloud" : "Update profiles from Orca Cloud")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(colors.primary)
                        Text(verbatim: hint)
                            .font(.system(size: 12))
                            .foregroundStyle(colors.onSurfaceVariant)
                        if let error = setup.orcaCloudError {
                            Text(verbatim: error)
                                .font(.system(size: 12))
                                .foregroundStyle(colors.error)
                                .padding(.top, 2)
                        }
                    }
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            if setup.orcaCloudAccount != nil {
                Button {
                    setup.orcaCloudSignOut()
                } label: {
                    Image(systemName: "rectangle.portrait.and.arrow.right")
                        .font(.system(size: 15))
                        .foregroundStyle(colors.onSurfaceVariant)
                        .frame(width: 32, height: 32)
                }
                .accessibilityLabel("Sign out")
            }
        }
        // Two buttons in one row: without a style of their own a tap would press both.
        .buttonStyle(.borderless)
        .disabled(setup.orcaCloudBusy || setup.importingProfiles)
        .sheet(item: $setup.orcaCloudAttempt) { attempt in
            NavigationStack {
                OrcaCloudLoginPage(setup: setup, attempt: attempt)
                    .ignoresSafeArea(edges: .bottom)
                    .navigationTitle(Text(verbatim: "Orca Cloud"))
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Close") { setup.orcaCloudAttempt = nil }
                        }
                    }
            }
        }
    }

    private var hint: String {
        switch setup.orcaCloudAccount {
        case nil: String(localized: "Sign in with your OrcaSlicer account")
        case "": String(localized: "Signed in")
        case let name?: String(localized: "Signed in as \(name)")
        }
    }
}

/// Orca's own login page. It asks for its configuration and answers through the `wx` handler, like in OrcaSlicer.
private struct OrcaCloudLoginPage: UIViewRepresentable {
    let setup: PrintSetupViewModel
    let attempt: OrcaCloud.Attempt

    private static let handler = "wx"

    func makeCoordinator() -> Coordinator { Coordinator(setup: setup, attempt: attempt) }

    func makeUIView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        // The page keeps its own copy of the sign-in, which would outlive a sign-out in the app.
        config.websiteDataStore = .nonPersistent()
        config.userContentController.add(context.coordinator, name: Self.handler)
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        view.load(URLRequest(url: OrcaCloud.loginURL))
        return view
    }

    func updateUIView(_: WKWebView, context _: Context) {}

    static func dismantleUIView(_ view: WKWebView, coordinator: Coordinator) {
        view.configuration.userContentController.removeScriptMessageHandler(forName: handler)
        coordinator.server?.close()
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        let setup: PrintSetupViewModel
        let attempt: OrcaCloud.Attempt
        var server: BambuLoopbackServer?

        init(setup: PrintSetupViewModel, attempt: OrcaCloud.Attempt) {
            self.setup = setup
            self.attempt = attempt
        }

        // Nothing but Orca's own page belongs in here, next to the message handler. Its links, like the terms,
        // open in the browser.
        func webView(
            _: WKWebView, decidePolicyFor action: WKNavigationAction,
            decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void
        ) {
            let inPage = action.targetFrame?.isMainFrame == false
            let allowed = inPage || OrcaCloud.isLoginPage(action.request.url)
            decisionHandler(allowed ? .allow : .cancel)
            if !allowed, action.navigationType == .linkActivated, let url = action.request.url, url.scheme == "https" {
                UIApplication.shared.open(url)
            }
        }

        func userContentController(_: WKUserContentController, didReceive message: WKScriptMessage) {
            guard message.frameInfo.isMainFrame, OrcaCloud.isLoginPage(message.frameInfo.request.url),
                  let text = message.body as? String,
                  let json = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
            else { return }
            let data = json["data"] as? [String: Any] ?? [:]
            switch json["command"] as? String {
            case "get_login_cmd":
                server?.close()
                let attempt = attempt
                server = try? BambuLoopbackServer(preferredPort: OrcaCloud.loginPort, parse: { attempt.parseCallback($0) })
                let config = attempt.loginConfig(port: server?.port ?? OrcaCloud.loginPort)
                message.webView?.evaluateJavaScript("window.postMessage(\(config), window.location.origin)")
            case "thirdparty_login":
                guard let url = (data["url"] as? String).flatMap(URL.init(string:)), OrcaCloud.isBrowserSignIn(url) else { return }
                openBrowser(url)
            case "user_login":
                guard let session = attempt.parseLogin(data) else { return }
                setup.orcaCloudSignIn(method: "page") { await $0.save(session) }
            default:
                break
            }
        }

        private func openBrowser(_ url: URL) {
            guard let server else { return }
            Task {
                do {
                    _ = try await WebAuthSession.authenticate(url: url, callbackURLScheme: BambuSocialLogin.appCallbackScheme)
                } catch WebAuthSessionError.cancelled {
                    return
                } catch {
                    setup.orcaCloudFailed(error.localizedDescription)
                    return
                }
                let attempt = attempt
                var answer = server.latestResult()
                for _ in 0 ..< 10 where answer == nil {
                    try? await Task.sleep(for: .milliseconds(50))
                    answer = server.latestResult()
                }
                let result = answer
                setup.orcaCloudSignIn(method: "browser") { cloud in
                    guard case .ticket(let code) = result else { throw OrcaCloud.Problem.unexpectedAnswer }
                    try await cloud.signIn(code: code, attempt: attempt)
                }
            }
        }
    }
}
