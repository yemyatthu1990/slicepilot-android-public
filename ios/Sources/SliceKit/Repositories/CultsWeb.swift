import Foundation
import UIKit
import WebKit

/// Cults put its "are you human" check in the way; only a person can pass it, on the page itself.
struct CultsCheckNeeded: Error {}

/// The Cults session is missing or has run out.
struct CultsSignedOut: LocalizedError {
    var errorDescription: String? { String(localized: "Your Cults3D sign-in expired. Sign in again to download.") }
}

/// Cults3D's own pages (`repo/CultsWeb.kt`), used the way a browser uses them: read a list or a model,
/// sign in to the user's account, claim a free creation, follow its download link. Cults answers a plain
/// HTTP client with 403, so the requests run inside a web view that is never shown. Its cookies live in
/// the app's web data store, which is the whole session; the password is sent once and not kept.
@MainActor
public enum CultsWeb {
    private static let host = "https://cults3d.com"
    private static let signInURL = URL(string: "\(host)/en/users/sign-in")!

    /// The site's smallest page, with no scripts of its own: a place to read the others from.
    private static let readerURL = URL(string: "\(host)/robots.txt")!

    private static var reading = false

    /// The last check did not clear by itself, so there is no point in waiting for the next one.
    fileprivate static var needsPerson = false

    /// A light page that every signed-in account has; signed out, it leads to the sign-in form.
    public static let ordersURL = URL(string: "\(host)/en/orders")!
    public static let logInChoiceURL = URL(string: "\(host)/en/log-in-choice")!

    /// True on a page Cults itself rendered (or `readerURL`), false on the check in front of it.
    public static let pageReady =
        "document.contentType==='text/plain'||!!document.querySelector('meta[name=csrf-token]')&&"
            + "(!location.pathname.includes('sign-in')||!!document.querySelector('input[name=\"user[password]\"]'))"

    /// What `call`, a function of `reader` that gets `argument`, finds on a public page; no account
    /// needed. A new visitor meets Cults' check first. It mostly clears by itself within seconds, so it
    /// gets `patience` seconds to do that before a person is asked.
    static func read(_ call: String, _ argument: String, patience: Double) async throws -> [String: Any] {
        // One at a time: the next one finds the check already passed.
        while reading { try await Task.sleep(for: .milliseconds(100)) }
        reading = true
        defer { reading = false }
        func read(from url: URL) async throws -> [String: Any] {
            let page = try await CultsHiddenPage(url, patience: patience)
            defer { page.close() }
            return try await page.run("\(reader)\nreturn \(call)(argument)", ["argument": argument])
        }
        do {
            return try await read(from: readerURL)
        } catch is CultsCheckNeeded where !needsPerson {
            // The page came from the cache, so only its request met the check, which needs a page to
            // clear on. This address is never in the cache.
            return try await read(from: URL(string: "\(readerURL)?\(Int(Date().timeIntervalSince1970))")!)
        }
    }

    /// True once the account is signed in, false when Cults refuses the email and password.
    static func signIn(email: String, password: String) async throws -> Bool {
        let page = try await CultsHiddenPage(signInURL)
        defer { page.close() }
        let answer = try await page.run(signInScript, ["email": email, "password": password])
        guard answer["signedIn"] as? Bool == true else { return false }
        await keepSession()
        return true
    }

    /// WebKit drops cookies without an end date when the app closes, which would ask for a new sign-in
    /// every day. Android's web view keeps them, so here Cults' own get a date.
    public static func keepSession() async {
        let store = WKWebsiteDataStore.default().httpCookieStore
        for cookie in await store.allCookies() where cookie.isSessionOnly && cookie.domain.hasSuffix("cults3d.com") {
            var properties = cookie.properties ?? [:]
            properties[.discard] = nil
            properties[.expires] = Date().addingTimeInterval(30 * 24 * 3600)
            if let kept = HTTPCookie(properties: properties) { await store.setCookie(kept) }
        }
    }

    /// Reads the signed-in user's liked designs and collections from Cults3D using the WebView's
    /// active session cookies. Throws `CultsSignedOut` if the session expired.
    static func savedModels(patience: Double) async throws -> [String: Any] {
        while reading { try await Task.sleep(for: .milliseconds(100)) }
        reading = true
        defer { reading = false }
        let page = try await CultsHiddenPage(ordersURL, patience: patience)
        defer { page.close() }
        let answer = try await page.run("\(reader)\n\(savedModelsScript)", [:])
        if answer["signedOut"] as? Bool == true { throw CultsSignedOut() }
        return answer
    }

    /// Saves the ZIP with all files of a free creation to `target`. "Buying" it for nothing is what the
    /// site's own download button does, and doing it twice returns the same order.
    static func freeDownload(slug: String, to target: URL, onProgress: @escaping (Int) -> Void) async throws {
        let page = try await CultsHiddenPage(ordersURL)
        defer { page.close() }
        let answer = try await page.run(freeOrderScript, ["slug": slug])
        if answer["signedOut"] as? Bool == true { throw CultsSignedOut() }
        guard let link = answer["link"] as? String,
              link.range(of: #"^/[a-z]{2}/downloads/\d+\?[A-Za-z0-9_=&%.\-]+$"#, options: .regularExpression) != nil,
              let url = URL(string: host + link)
        else { throw noLink }
        try await page.save(url, to: target, onProgress: onProgress)
    }

    static var noLink: ModelBrowserError {
        .message(String(localized: "Cults3D has no download link for this model."))
    }

    // MARK: Blocking what Cults' pages load from elsewhere

    /// Keeps out what a Cults page loads from other sites, except its human check: ads and trackers take
    /// most of the loading time. Other sites' own pages, like Google's sign-in, load untouched.
    public static func blockExtras(in controller: WKUserContentController, images: Bool = false) async {
        let top = #""if-top-url":["^https://([^/]+\\.)?cults3d\\.com/"]"#
        let rules = """
        [{"trigger":{"url-filter":"^https?://","load-type":["third-party"],\(top)},"action":{"type":"block"}},
        \(images ? #"{"trigger":{"url-filter":"^https?://","resource-type":["image","media"],\#(top)},"action":{"type":"block"}},"# : "")
        {"trigger":{"url-filter":"^https://([^/]+\\\\.)?challenges\\\\.cloudflare\\\\.com/"},"action":{"type":"ignore-previous-rules"}},
        {"trigger":{"url-filter":"^https://cults3d\\\\.com/cdn-cgi/"},"action":{"type":"ignore-previous-rules"}}]
        """
        await use(rules, named: images ? "cults-quiet" : "cults-only", in: controller)
    }

    /// Takes the ads off a Cults page the user sees, and the boxes kept free for them. Many of them pose
    /// as a Download button, next to the real one or on top of it. Only the ad servers are named here,
    /// so payments, videos and the cookie question keep working.
    ///
    /// The boxes are hidden by a script, not by a rule: in x86Sim WebKit stopped applying the rules
    /// partway through the page, and the ads came back.
    public static func blockAds(in controller: WKUserContentController) async {
        controller.addUserScript(WKUserScript(source: hideAdBoxes, injectionTime: .atDocumentStart, forMainFrameOnly: true))
        let rules = ["opti-digital.com", "optidigital.com", "doubleclick.net", "googlesyndication.com"].map { host in
            let filter = host.replacingOccurrences(of: ".", with: #"\\."#)
            return #"{"trigger":{"url-filter":"^https?://([^/]+\\.)?\#(filter)/"},"action":{"type":"block"}}"#
        }
        await use("[\(rules.joined(separator: ","))]", named: "cults-no-ads", in: controller)
    }

    private static let hideAdBoxes = """
    if(/(^|\\.)cults3d\\.com$/.test(location.hostname)){
    const s=new CSSStyleSheet();
    s.replaceSync('.cultszone,[id^="google_ads_iframe"],ins[id^="gpt_unit_"],.opd_adsticky{display:none!important}');
    document.adoptedStyleSheets=[...document.adoptedStyleSheets,s]}
    """

    private static func use(_ rules: String, named name: String, in controller: WKUserContentController) async {
        do {
            let list = try await WKContentRuleListStore.default()
                .compileContentRuleList(forIdentifier: name, encodedContentRuleList: rules)
            if let list { controller.add(list) }
        } catch {
            NSLog("[CultsWeb] rules not used: \(error)")
        }
    }

    // MARK: Scripts

    private static let ask =
        "const ask=async(u,o)=>{const r=await fetch(u,o);"
            + "if(r.headers.get('cf-mitigated')==='challenge')throw 'check';return r};"

    /// Runs `body` with every failure turned into an answer.
    static func answering(_ body: String) -> String {
        "try{return JSON.stringify(await(async()=>{\(ask)\(body)})())}catch(e){return JSON.stringify({failed:String(e)})}"
    }

    /// Reads the site's pages into small objects: `list(path)` gives a page of model cards, `model(slug)`
    /// one model. When Cults changes its pages this is what breaks, with "cults_page_changed" in the
    /// events. `repo/CultsWeb.kt` has the same script.
    private static let reader = #"""
    const text=e=>e?e.textContent.replace(/\s+/g,' ').trim():'';
    const page=async p=>{
      const r=await ask(p,{headers:{accept:'text/html'}});
      if([400,404,406,410].includes(r.status))return null;
      if(!r.ok)throw 'HTTP '+r.status;
      const d=new DOMParser().parseFromString(await r.text(),'text/html');
      d.at=r.url;return d};
    const at=(e,...n)=>n.map(k=>e.getAttribute(k)).find(Boolean)||'';
    const pic=e=>{
      const m=e.querySelector('[data-painting-target=img]')||e.querySelector('img,video');if(!m)return'';
      if(m.tagName==='VIDEO')return at(m,'poster');
      const s=at(m,'data-src','src'),w=e.querySelector('source[type="image/webp"]');
      return/\.gif$/i.test(s)?(w?at(w,'data-srcset','srcset'):''):s};
    const cost=e=>{
      if(!e)return'';const c=e.cloneNode(true);
      c.querySelectorAll('del,[class*=percentage]').forEach(x=>x.remove());
      const t=text(c);return/[1-9]/.test(t)?t:''};
    const plain=e=>{
      const c=e.cloneNode(true);
      c.querySelectorAll('div').forEach(x=>x.querySelector('[id^=counters-],form,.btn')&&x.remove());
      c.querySelectorAll('br').forEach(x=>x.replaceWith('\u0001'));
      c.querySelectorAll('li').forEach(x=>x.prepend('\u0001• '));
      c.querySelectorAll('p,ul,ol,h1,h2,h3,h4,h5,h6').forEach(x=>x.append('\u0001\u0001'));
      return c.textContent.replace(/\s+/g,' ').replace(/ ?\u0001 ?/g,'\n').replace(/\n{3,}/g,'\n\n').trim()};
    const list=async p=>{
      const d=await page(p);if(!d||/^0\D/.test(text(d.querySelector('h1'))))return{rows:[]};
      const rows=[...d.querySelectorAll('article.crea')].map(c=>{
        const a=c.querySelector('a[href*="/3d-model/"]');
        return a&&{slug:a.getAttribute('href').split(/[?#]/)[0].split('/').pop(),name:text(c.querySelector('.tbox-title:not(.crea-price)'))||a.title,
          image:pic(c),price:cost(c.querySelector('.crea-price,.crea__discount'))}});
      if(!rows.some(r=>r&&r.slug))throw 'layout';
      return{rows:rows.filter(r=>r&&r.slug)}};
    const model=async slug=>{
      const d=await page('/en/creations/'+encodeURIComponent(slug));if(!d)return{gone:true};
      const ld=[...d.querySelectorAll('script[type="application/ld+json"]')].flatMap(s=>{try{return[].concat(JSON.parse(s.textContent))}catch(e){return[]}})
        .find(o=>o['@type']==='MediaObject');
      if(!ld)throw 'layout';
      const count=w=>{
        const m=[...d.querySelectorAll('[id^=counters-creation] li')].map(l=>text(l).match(/^([\d.,]+)([kM]?) (\w+?)s?$/)).find(m=>m&&m[3]===w);
        return m?Math.round(parseFloat(m[1].replace(/,/g,''))*({k:1e3,M:1e6}[m[2]]||1)):-1};
      const buy=d.querySelector('.product__infos .btn-group--large');
      const about=[...d.querySelectorAll('.creation-page__tab-section')].filter(s=>s.querySelector('.rich'))
        .map((s,i)=>(i?text(s.querySelector('h2'))+'\n':'')+plain(s.querySelector('.rich')));
      const names={'CULTS PU':'Cults Private Use','CULTS CU':'Cults Commercial Use','CULTS CU-ND':'Cults Commercial Use, No Derivatives'};
      const lic=text(d.querySelector('.information-table a[rel=license]'));
      return{url:d.at,name:ld.name||text(d.querySelector('h1')),author:(ld.creator||{}).name||'',published:ld.datePublished||'',
        price:cost(buy&&buy.querySelector('.btn-group-end')),
        free:!!buy&&!!(buy.closest('form[action*="/free_orders"]')||buy.matches('[href*="/open_priced_lines/"]')),
        tip:!!buy&&buy.matches('[href*="/open_priced_lines/"]'),
        images:[...d.querySelectorAll('.slides__trigger')].map(pic).filter(Boolean),
        files:[...d.querySelectorAll('.information-table li.block>span:first-of-type')].map(text).filter(Boolean),
        likes:count('like'),downloads:count('download'),
        license:names[lic]||lic,description:about.join('\n\n').trim()||ld.description||''}};
    """#

    private static let signInScript = """
    if(!location.pathname.includes('sign-in'))return{signedIn:true};
    const pw=document.querySelector('input[name="user[password]"]');
    const b=new URLSearchParams(new FormData(pw.form));
    b.set('user[email]',email);
    b.set('user[password]',password);
    const r=pw.form.querySelector('input[type=checkbox][name="user[remember_me]"]');
    if(r)b.set(r.name,r.value||'1');
    const c=pw.form.querySelector('[type=submit][name]');
    if(c)b.set(c.name,c.value);
    await ask(pw.form.getAttribute('action')||'/en/users/sign-in',{method:'POST',body:b,redirect:'manual'});
    return{signedIn:(await ask('/en/orders',{redirect:'manual'})).status===200};
    """

    private static let freeOrderScript = #"""
    if(!location.pathname.endsWith('/orders'))return{signedOut:true};
    const f=await ask('/en/free_orders?creation_slug='+encodeURIComponent(slug),
      {method:'POST',headers:{'X-CSRF-Token':document.querySelector('meta[name=csrf-token]').content}});
    if(new URL(f.url).pathname.includes('sign-in'))return{signedOut:true};
    const d=new DOMParser().parseFromString(await f.text(),'text/html');
    const l=[...new Set([...d.querySelectorAll('a[href*="/downloads/"]')].map(a=>a.getAttribute('href')))]
      .filter(h=>/^\/[a-z]{2}\/downloads\/\d+\?/.test(h));
    return{link:l.find(h=>h.includes('creation='))||(l.length===1?l[0]:'')};
    """#

    private static let savedModelsScript = #"""
    if(location.pathname.includes('sign-in')||!location.pathname.endsWith('/orders'))return{signedOut:true};
    const cardsOf=d=>{
      if(!d)return[];
      return[...d.querySelectorAll('article.crea')].map(c=>{
        const a=c.querySelector('a[href*="/3d-model/"]');
        return a&&{slug:a.getAttribute('href').split(/[?#]/)[0].split('/').pop(),
          name:text(c.querySelector('.tbox-title:not(.crea-price)'))||a.title,
          image:pic(c),price:cost(c.querySelector('.crea-price,.crea__discount'))}}).filter(r=>r&&r.slug)};
    const links=[...document.querySelectorAll('a[href*="/users/"]')].map(a=>a.getAttribute('href')||'');
    const skip=/^\/(?:[a-z]{2}\/)?users\/(sign-in|sign-up|sign-out|edit|password|confirmation|unlock|new)(?:[/?#]|$)/i;
    let userBase='';
    for(const h of links){
      if(skip.test(h))continue;
      const m=h.match(/^(\/(?:[a-z]{2}\/)?users\/[^/?#]+)/);
      if(m&&(h.includes('/likes')||h.includes('/collections')||h.includes('/creations'))){userBase=m[1];break}
      if(m&&!userBase)userBase=m[1];
    }
    const seen=new Set();const rows=[];
    const add=rs=>{for(const r of rs){if(r&&r.slug&&!seen.has(r.slug)){seen.add(r.slug);rows.push(r)}}};
    if(userBase){
      try{
        const colDoc=await page(userBase+'/collections');
        if(colDoc){
          const cols=[...new Set([...colDoc.querySelectorAll('a[href*="/design-collections/"]')]
            .map(a=>a.getAttribute('href')).filter(Boolean))].slice(0,4);
          for(const cp of cols){try{add(cardsOf(await page(cp)))}catch(e){}}
        }
      }catch(e){}
      try{add(cardsOf(await page(userBase+'/likes')))}catch(e){}
    }
    return{rows};
    """#
}

/// One unseen page. It sits behind the app's own screen, because WebKit puts pages without a window to
/// sleep.
@MainActor
private final class CultsHiddenPage: NSObject, WKNavigationDelegate {
    private let view: WKWebView
    private var committed = false
    private var failure: Error?
    private var saver: WebFileSaver?

    private static let pageTimeout = 20.0
    private static let scriptTimeout = 45.0

    /// Loads `url` and waits for a real Cults page, giving a check in the way `patience` seconds to clear.
    init(_ url: URL, patience: Double = 0) async throws {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .default()
        await CultsWeb.blockExtras(in: config.userContentController, images: true)
        view = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: config)
        view.isUserInteractionEnabled = false
        view.accessibilityElementsHidden = true
        super.init()
        view.navigationDelegate = self
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        scenes.compactMap(\.keyWindow).first?.insertSubview(view, at: 0)
        do {
            try await open(url, patience: patience)
        } catch {
            close()
            throw error
        }
    }

    private func open(_ url: URL, patience: Double) async throws {
        let began = Date()
        view.load(URLRequest(url: url))
        while true {
            if let failure { throw failure }
            if committed {
                if await isTrue(CultsWeb.pageReady) { break }
                let patient = !CultsWeb.needsPerson && Date().timeIntervalSince(began) < patience
                if !patient, await isTrue("!!window._cf_chl_opt") {
                    log("check still there", since: began)
                    CultsWeb.needsPerson = true
                    throw CultsCheckNeeded()
                }
            }
            if Date().timeIntervalSince(began) > Self.pageTimeout + patience { throw URLError(.timedOut) }
            try await Task.sleep(for: .milliseconds(200))
        }
        log("page ready", since: began)
    }

    /// Runs an async script body in the page, out of reach of the page's own scripts, and returns the
    /// object it resolves to.
    func run(_ body: String, _ arguments: [String: String]) async throws -> [String: Any] {
        let began = Date()
        let once = Once()
        let text = await withCheckedContinuation { continuation in
            once.continuation = continuation
            view.callAsyncJavaScript(CultsWeb.answering(body), arguments: arguments, in: nil, in: .defaultClient) { result in
                once.finish(try? result.get() as? String)
            }
            Task {
                try? await Task.sleep(for: .seconds(Self.scriptTimeout))
                once.finish(nil)
            }
        }
        if let failure { throw failure }
        guard let text, let answer = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] else {
            throw URLError(.timedOut)
        }
        log("requests done", since: began)
        guard let failed = answer["failed"] as? String else {
            CultsWeb.needsPerson = false
            return answer
        }
        if failed == "check" { throw CultsCheckNeeded() }
        NSLog("[CultsWeb] page request failed: \(failed)")
        if failed == "layout" { FirebaseTelemetry.logEvent("cults_page_changed") }
        throw URLError(.networkConnectionLost)
    }

    /// Navigates to a download link and saves the file it turns into.
    func save(_ url: URL, to target: URL, onProgress: @escaping (Int) -> Void) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            var waiting: CheckedContinuation<Void, Error>? = continuation
            let saver = WebFileSaver(target: { _ in target }, onProgress: onProgress) { result in
                waiting?.resume(with: result.map { _ in () })
                waiting = nil
            }
            self.saver = saver
            view.load(URLRequest(url: url))
            Task {
                try? await Task.sleep(for: .seconds(Self.scriptTimeout))
                if !saver.started { saver.fail(CultsWeb.noLink) }
            }
        }
    }

    func close() {
        view.stopLoading()
        view.navigationDelegate = nil
        view.removeFromSuperview()
    }

    private func isTrue(_ script: String) async -> Bool {
        let once = Once()
        return await withCheckedContinuation { continuation in
            once.continuation = continuation
            view.evaluateJavaScript(script) { value, _ in once.finish(value as? Bool == true ? "true" : nil) }
            // A dead or replaced page may never answer.
            Task {
                try? await Task.sleep(for: .seconds(5))
                once.finish(nil)
            }
        } != nil
    }

    private func log(_ step: String, since began: Date) {
        NSLog("[CultsWeb] \(step) in \(Int(Date().timeIntervalSince(began) * 1000)) ms")
    }

    private func fail(_ error: Error) {
        if let saver { saver.fail(error) } else { failure = error }
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) { committed = true }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if !WebFileSaver.isInterruption(error) { fail(error) }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { fail(URLError(.networkConnectionLost)) }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        action.targetFrame?.isMainFrame != true || Cults3dAPI.isCultsUrl(action.request.url) ? .allow : .cancel
    }

    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        guard saver != nil, response.isForMainFrame else { return .allow }
        // A page instead of a file: the link no longer leads to one.
        guard WebFileSaver.isFile(response), Cults3dAPI.isCultsUrl(response.response.url) else {
            fail(CultsWeb.noLink)
            return .cancel
        }
        return .download
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        saver?.take(download)
    }
}

/// Resumes a continuation once, whoever answers first.
@MainActor
private final class Once {
    var continuation: CheckedContinuation<String?, Never>?

    func finish(_ value: String?) {
        continuation?.resume(returning: value)
        continuation = nil
    }
}

/// Saves the file a web page offers, with that page's own session.
@MainActor
public final class WebFileSaver: NSObject, WKDownloadDelegate {
    private let target: (String) -> URL
    private let onProgress: (Int) -> Void
    private var onDone: ((Result<URL, Error>) -> Void)?
    private var destination: URL?
    private var download: WKDownload?
    private var observation: NSKeyValueObservation?

    public var started: Bool { download != nil }

    /// `target` turns the name the site suggests into the place to save to.
    public init(
        target: @escaping (String) -> URL,
        onProgress: @escaping (Int) -> Void,
        onDone: @escaping (Result<URL, Error>) -> Void
    ) {
        self.target = target
        self.onProgress = onProgress
        self.onDone = onDone
    }

    /// Whether a page load turned out to be a file rather than a page.
    public static func isFile(_ response: WKNavigationResponse) -> Bool {
        let disposition = (response.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition")
        return !response.canShowMIMEType || disposition?.lowercased().hasPrefix("attachment") == true
    }

    /// A page load that ends because it became a download, or was stopped, is reported as an "error" too.
    public static func isInterruption(_ error: Error) -> Bool {
        let e = error as NSError
        return (e.domain == "WebKitErrorDomain" && e.code == 102) || (e.domain == NSURLErrorDomain && e.code == NSURLErrorCancelled)
    }

    /// The cache folder every model download lands in.
    public static func cacheTarget(_ name: String) -> URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("downloads", isDirectory: true)
            .appendingPathComponent(ModelBrowserHTTP.sanitizeFilename(name))
    }

    public func take(_ download: WKDownload) {
        self.download = download
        download.delegate = self
        observation = download.progress.observe(\.fractionCompleted) { [weak self] progress, _ in
            let done = progress.fractionCompleted
            let percent = done.isFinite ? min(max(Int(done * 100), 0), 100) : 0
            Task { @MainActor in self?.onProgress(percent) }
        }
    }

    public func fail(_ error: Error) { finish(.failure(error)) }

    private func finish(_ result: Result<URL, Error>) {
        observation = nil
        onDone?(result)
        onDone = nil
    }

    public func download(
        _ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String
    ) async -> URL? {
        let url = target(suggestedFilename)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        // WebKit refuses to overwrite.
        try? FileManager.default.removeItem(at: url)
        destination = url
        return url
    }

    public func downloadDidFinish(_ download: WKDownload) {
        if let destination { finish(.success(destination)) } else { finish(.failure(URLError(.cannotCreateFile))) }
    }

    public func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        finish(.failure(error))
    }
}
