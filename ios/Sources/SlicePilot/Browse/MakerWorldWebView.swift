//
//  MakerWorldWebView.swift
//
//  Port of `android/app/src/main/java/world/yemyat/slicepilot/ui/MakerWorldWebView.kt`.
//  In-app `WKWebView` for MakerWorld sign-in (Cloudflare/web session cookie capture +
//  `localStorage` Bambu token bridge) and MakerLab Parametric Model Maker fallback
//  (extracting `__NEXT_DATA__` OpenSCAD source and hooking `scad/modelv2` generation results).
//

import SliceKit
import SwiftUI
import WebKit

struct MakerWorldWebViewScreen: View {
    let url: URL
    let title: String
    var bannerHint: String? = nil
    var customizer: MakerworldCustomizer? = nil
    var parametricInfo: ParametricInfo? = nil
    var onCookies: (String) -> Void = { _ in }
    var onWebSession: (_ accessToken: String, _ refreshToken: String, _ uid: String) -> Void = { _, _, _ in }
    var onHarvestedScad: (String) -> Void = { _ in }
    var onHarvestedPayload: (String) -> Void = { _ in }
    var onLoadGeneratedModel: (String) -> Void = { _ in }
    var onDismiss: () -> Void

    @Environment(\.appColorScheme) private var colors
    @State private var loadingProgress: Double = 0
    @State private var capturedJob: MakerworldRenderJob? = nil
    @State private var downloadingResult = false
    @State private var errorMessage: String? = nil

    var body: some View {
        VStack(spacing: 0) {
            // Top bar
            HStack(spacing: 10) {
                Button(action: onDismiss) {
                    Image(systemName: "chevron.left")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(colors.onSurface)
                        .frame(width: 36, height: 36)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Back")

                Text(title)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(colors.onSurface)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Button("Done", action: onDismiss)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(colors.primary)
                    .buttonStyle(.plain)
            }
            .padding(.horizontal, Space.md)
            .padding(.vertical, 8)
            .background(colors.surface)

            if loadingProgress > 0 && loadingProgress < 1.0 {
                ProgressView(value: loadingProgress)
                    .tint(colors.primary)
            }

            if let hint = bannerHint, !hint.isEmpty {
                Text(hint)
                    .font(.system(size: 12))
                    .foregroundStyle(colors.onSurfaceVariant)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, Space.md)
                    .padding(.vertical, 8)
                    .background(colors.surfaceVariant.opacity(0.65))
            }

            if let err = errorMessage {
                Text(err)
                    .font(.system(size: 12))
                    .foregroundStyle(colors.error)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, Space.md)
                    .padding(.vertical, 6)
                    .background(colors.errorContainer.opacity(0.4))
            }

            MakerWorldWKRepresentable(
                url: url,
                onProgress: { loadingProgress = $0 },
                onCookies: onCookies,
                onWebSession: onWebSession,
                onHarvestedScad: onHarvestedScad,
                onHarvestedPayload: onHarvestedPayload,
                onPmmResult: { json in
                    if let job = MakerworldCustomizer.parseJobFromJSONString(json) {
                        capturedJob = job
                    }
                }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if let job = capturedJob, let customizer {
                VStack(spacing: 0) {
                    Divider()
                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Custom model ready")
                                .font(.system(size: 14, weight: .bold))
                                .foregroundStyle(colors.onSurface)
                            Text("Load directly into SlicePilot to slice & print")
                                .font(.system(size: 12))
                                .foregroundStyle(colors.onSurfaceVariant)
                        }
                        Spacer()
                        BrandButton(
                            text: downloadingResult ? "Loading…" : "Load model",
                            onClick: {
                                guard !downloadingResult else { return }
                                downloadingResult = true
                                errorMessage = nil
                                let stem = parametricInfo?.modelName ?? title
                                Task {
                                    do {
                                        let localURL = try await customizer.downloadResult(job: job, stem: stem)
                                        await MainActor.run {
                                            downloadingResult = false
                                            onLoadGeneratedModel(localURL.path)
                                        }
                                    } catch {
                                        await MainActor.run {
                                            downloadingResult = false
                                            errorMessage = error.localizedDescription
                                        }
                                    }
                                }
                            },
                            role: .Primary,
                            loading: downloadingResult,
                            height: ButtonSize.Small
                        )
                    }
                    .padding(.horizontal, Space.md)
                    .padding(.vertical, 10)
                    .background(colors.surface)
                }
            }
        }
        .background(colors.background)
    }
}

// MARK: - WKWebView Representable + JS Hooks

private struct MakerWorldWKRepresentable: UIViewRepresentable {
    let url: URL
    let onProgress: (Double) -> Void
    let onCookies: (String) -> Void
    let onWebSession: (String, String, String) -> Void
    let onHarvestedScad: (String) -> Void
    let onHarvestedPayload: (String) -> Void
    let onPmmResult: (String) -> Void

    private static let handlerName = "slicepilotBridge"

    private static let hookJS = """
    try {
      if (!window.__slicepilotHooked) {
        window.__slicepilotHooked = true;
        var postSP = function (obj) {
          try {
            if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.slicepilotBridge) {
              window.webkit.messageHandlers.slicepilotBridge.postMessage(JSON.stringify(obj));
            }
          } catch (e) {}
        };
        var noteReq = function (url, body) {
          try {
            var u = String(url || '');
            if (/modelv2/.test(u) && body) {
              postSP({ command: 'pmm_request', body: String(body) });
            }
          } catch (e) {}
        };
        var noteResp = function (url, text) {
          try {
            var u = String(url || '');
            if (!/modelv2/.test(u) || !text) return;
            if (text.indexOf('"success"') >= 0 && (text.indexOf('stlUrl') >= 0 || text.indexOf('objUrl') >= 0)) {
              postSP({ command: 'pmm_result', body: String(text) });
            }
          } catch (e) {}
        };
        if (window.fetch) {
          var origFetch = window.fetch;
          window.fetch = function (input, init) {
            var url = typeof input === 'string' ? input : (input && input.url) || '';
            if (init && init.body) noteReq(url, init.body);
            return origFetch.apply(this, arguments).then(function (resp) {
              try {
                if (/modelv2/.test(url)) {
                  resp.clone().text().then(function (t) { noteResp(url, t); }).catch(function () {});
                }
              } catch (e) {}
              return resp;
            });
          };
        }
        var origOpen = XMLHttpRequest.prototype.open;
        var origSend = XMLHttpRequest.prototype.send;
        XMLHttpRequest.prototype.open = function (method, url) {
          this.__spUrl = url;
          return origOpen.apply(this, arguments);
        };
        XMLHttpRequest.prototype.send = function (body) {
          noteReq(this.__spUrl, body);
          var self = this;
          this.addEventListener('load', function () {
            try { noteResp(self.__spUrl, self.responseText); } catch (e) {}
          });
          return origSend.apply(this, arguments);
        };
      }
    } catch (e) {}
    """

    private static let readSessionJS = """
    (function () {
      try {
        var uid = '';
        try { uid = JSON.parse(localStorage.getItem('bbl-app-user-profile') || '{}').uidStr || ''; } catch (e) {}
        return JSON.stringify({
          access: localStorage.getItem('bbl-app-access-token') || '',
          refresh: localStorage.getItem('bbl-app-refresh-token') || '',
          uid: uid
        });
      } catch (e) { return ''; }
    })();
    """

    private static let extractSourceJS = """
    (function () {
      var hits = [];
      function scan(o, depth) {
        if (!o || depth > 7) return;
        var keys = Object.keys(o);
        for (var i = 0; i < keys.length; i++) {
          var k = keys[i], v = o[k];
          if (typeof v === 'string' && v.length > 200 &&
              (k === 'protectedScadContent' || k === 'scadContent' || k === 'code' ||
               (v.indexOf('/* [') >= 0 && v.indexOf('=') > 0))) hits.push(v);
          else if (v && typeof v === 'object') scan(v, depth + 1);
        }
      }
      try {
        var el = document.getElementById('__NEXT_DATA__');
        if (el) scan(JSON.parse(el.textContent), 0);
      } catch (e) {}
      if (!hits.length) return '';
      hits.sort(function (a, b) { return b.length - a.length; });
      return hits[0];
    })();
    """

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = .default()
        cfg.allowsInlineMediaPlayback = true
        let ucc = WKUserContentController()
        ucc.add(context.coordinator, name: Self.handlerName)
        ucc.addUserScript(WKUserScript(source: Self.hookJS, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        cfg.userContentController = ucc

        let webView = WKWebView(frame: .zero, configuration: cfg)
        webView.navigationDelegate = context.coordinator
        webView.allowsBackForwardNavigationGestures = true
        context.coordinator.observe(webView)
        webView.load(URLRequest(url: url))
        return webView
    }

    func updateUIView(_ uiView: WKWebView, context: Context) {
        context.coordinator.parent = self
    }

    static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
        uiView.configuration.userContentController.removeScriptMessageHandler(forName: handlerName)
        coordinator.teardown()
    }

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        var parent: MakerWorldWKRepresentable
        private var progressObs: NSKeyValueObservation?
        private var lastAccessToken = ""

        init(_ parent: MakerWorldWKRepresentable) {
            self.parent = parent
        }

        func observe(_ webView: WKWebView) {
            progressObs = webView.observe(\.estimatedProgress, options: [.new]) { [weak self] wv, _ in
                let p = wv.estimatedProgress
                Task { @MainActor in
                    self?.parent.onProgress(p)
                }
            }
        }

        func teardown() {
            progressObs?.invalidate()
            progressObs = nil
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            harvestCookiesAndSession(webView)
            harvestScadSource(webView)
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let text = message.body as? String,
                  let data = text.data(using: .utf8),
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let cmd = obj["command"] as? String,
                  let body = obj["body"] as? String
            else { return }
            if cmd == "pmm_request" {
                parent.onHarvestedPayload(body)
            } else if cmd == "pmm_result" {
                parent.onPmmResult(body)
            }
        }

        private func harvestCookiesAndSession(_ webView: WKWebView) {
            webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { [weak self] cookies in
                let mwCookies = cookies.filter {
                    $0.domain.localizedCaseInsensitiveContains("makerworld")
                        || $0.domain.localizedCaseInsensitiveContains("bambulab")
                }
                let header = mwCookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
                Task { @MainActor in
                    if !header.isEmpty {
                        self?.parent.onCookies(header)
                    }
                }
            }
            webView.evaluateJavaScript(MakerWorldWKRepresentable.readSessionJS) { [weak self] result, _ in
                guard let self,
                      let raw = result as? String, !raw.isEmpty,
                      let data = raw.data(using: .utf8),
                      let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                else { return }
                let access = (obj["access"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let refresh = (obj["refresh"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let uid = (obj["uid"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if !access.isEmpty && access != self.lastAccessToken {
                    self.lastAccessToken = access
                    self.parent.onWebSession(access, refresh, uid)
                }
            }
        }

        private func harvestScadSource(_ webView: WKWebView) {
            webView.evaluateJavaScript(MakerWorldWKRepresentable.extractSourceJS) { [weak self] result, _ in
                guard let scad = result as? String, scad.count > 100 else { return }
                self?.parent.onHarvestedScad(scad)
            }
        }
    }
}
