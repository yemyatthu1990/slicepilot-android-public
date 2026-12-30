package world.yemyat.slicepilot.repo

import android.annotation.SuppressLint
import android.content.Context
import android.webkit.CookieManager
import android.webkit.RenderProcessGoneDetail
import android.webkit.WebResourceError
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebView
import android.webkit.WebViewClient
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import org.json.JSONObject
import org.json.JSONTokener
import world.yemyat.slicepilot.AppStrings
import world.yemyat.slicepilot.R
import world.yemyat.slicepilot.tracking.EventNotifier
import java.io.IOException
import java.net.SocketTimeoutException

/** Cults put its "are you human" check in the way; only a person can pass it, on the page itself. */
internal class CultsCheckNeeded : IOException("Cults3D wants a human check")

/** The Cults session is missing or has run out. */
internal class CultsSignedOut : IOException(AppStrings.get(R.string.cl_cults_sign_in_expired))

/**
 * Cults3D's own pages, used the way a browser uses them: read a list or a model, sign in to the user's
 * account, claim a free creation, follow its download link. Cults answers a plain HTTP client with 403,
 * so the requests run inside a web view that is never shown. Its cookies live in the app's cookie
 * store, which is the whole session; the password is sent once and not kept.
 */
internal class CultsWeb(
    private val context: Context,
) {
    private val lock = Mutex()

    /** The last check did not clear by itself, so there is no point in waiting for the next one. */
    @Volatile private var needsPerson = false

    /**
     * What [call], a function of [JS_READ], finds on a public page; no account needed. A new visitor
     * meets Cults' check first. It mostly clears by itself within seconds, so it gets [patienceMs] to do
     * that before a person is asked.
     */
    suspend fun read(
        call: String,
        patienceMs: Long,
    ): JSONObject {
        val script = "$JS_READ return $call"
        return try {
            onPage(READER_URL, patienceMs) { run(script) }
        } catch (e: CultsCheckNeeded) {
            if (needsPerson) throw e
            // The page came from the cache, so only its request met the check, which needs a page to
            // clear on. This address is never in the cache.
            onPage("$READER_URL?${System.currentTimeMillis()}", patienceMs) { run(script) }
        }
    }

    /** True once the account is signed in, false when Cults refuses the email and password. */
    suspend fun signIn(
        email: String,
        password: String,
    ): Boolean =
        onPage(SIGN_IN_URL) {
            val answer = run(signInScript(email, password))
            if (answer.optBoolean("signedIn")) CookieManager.getInstance().flush()
            answer.optBoolean("signedIn")
        }

    /**
     * Reads the signed-in user's liked designs and collections from Cults3D using the WebView's
     * active session cookies. Throws [CultsSignedOut] if the session expired.
     */
    suspend fun savedModels(patienceMs: Long): JSONObject =
        onPage(ORDERS_URL, patienceMs) {
            val answer = run("$JS_READ $SAVED_MODELS_SCRIPT")
            if (answer.optBoolean("signedOut")) throw CultsSignedOut()
            answer
        }

    /**
     * A short-lived link to the ZIP with all files of a free creation. "Buying" it for nothing is what
     * the site's own download button does, and doing it twice returns the same order.
     */
    suspend fun freeDownload(slug: String): ModelFile =
        onPage(ORDERS_URL) {
            val answer = run(freeOrderScript(slug))
            if (answer.optBoolean("signedOut")) throw CultsSignedOut()
            val link =
                answer.optString("link").takeIf(DOWNLOAD_PATH::matches)
                    ?: throw IOException(AppStrings.get(R.string.cl_cults_no_download_link))
            val offered = offer(HOST + link)
            if (!Cults3dApi.isCultsUrl(offered.url)) throw IOException(AppStrings.get(R.string.cl_cults_no_download_link))
            offered
        }

    private suspend fun <T> onPage(
        url: String,
        patienceMs: Long = 0,
        block: suspend Page.() -> T,
    ): T =
        lock.withLock {
            withContext(Dispatchers.Main) {
                // A phone whose web view is disabled or being updated throws here.
                val view =
                    try {
                        WebView(context)
                    } catch (e: RuntimeException) {
                        throw IOException(AppStrings.get(R.string.cl_network_request_failed), e)
                    }
                val page = Page(view)
                try {
                    if (!page.open(url, if (needsPerson) 0 else patienceMs)) {
                        needsPerson = true
                        throw CultsCheckNeeded()
                    }
                    page.block().also { needsPerson = false }
                } finally {
                    page.close()
                }
            }
        }

    @SuppressLint("SetJavaScriptEnabled")
    private class Page(
        private val view: WebView,
    ) {
        private var failure: String? = null
        private val offered = CompletableDeferred<ModelFile>()
        private var started = false

        init {
            view.settings.javaScriptEnabled = true
            view.settings.domStorageEnabled = true
            view.settings.allowFileAccess = false
            view.settings.allowContentAccess = false
            CookieManager.getInstance().setAcceptCookie(true)
            view.setDownloadListener { url, userAgent, _, _, _ ->
                offered.complete(ModelFile(name = "cults.zip", url = url, sizeBytes = null, webUserAgent = userAgent))
            }
            view.webViewClient =
                object : WebViewClient() {
                    override fun onPageStarted(
                        view: WebView,
                        url: String?,
                        favicon: android.graphics.Bitmap?,
                    ) {
                        started = true
                    }

                    override fun shouldOverrideUrlLoading(
                        view: WebView,
                        request: WebResourceRequest,
                    ): Boolean = request.isForMainFrame && !Cults3dApi.isCultsUrl(request.url?.toString())

                    override fun shouldInterceptRequest(
                        view: WebView,
                        request: WebResourceRequest,
                    ): WebResourceResponse? =
                        blockedExtra(request.url?.toString(), request.requestHeaders["Accept"]?.startsWith("image/") == true)

                    override fun onReceivedError(
                        view: WebView,
                        request: WebResourceRequest,
                        error: WebResourceError,
                    ) {
                        // A link that turns into a download also ends the page load, as an "error".
                        if (request.isForMainFrame && !started) fail(AppStrings.get(R.string.cl_network_request_failed))
                    }

                    // Unhandled, a dead renderer takes the whole app with it.
                    override fun onRenderProcessGone(
                        view: WebView,
                        detail: RenderProcessGoneDetail,
                    ): Boolean {
                        fail(AppStrings.get(R.string.cl_network_request_failed))
                        return true
                    }
                }
        }

        private fun fail(message: String) {
            failure = message
        }

        private fun checkAlive() {
            failure?.let { throw IOException(it) }
        }

        /** Loads [url] and waits for a real Cults page; false when a check is still there after [patienceMs]. */
        suspend fun open(
            url: String,
            patienceMs: Long,
        ): Boolean {
            val began = System.currentTimeMillis()
            view.loadUrl(url)
            val ready =
                withTimeoutOrNull(PAGE_TIMEOUT_MS + patienceMs) {
                    while (!started || eval(PAGE_READY) != true) {
                        checkAlive()
                        val patient = System.currentTimeMillis() - began < patienceMs
                        if (!patient && started && eval(CHECK_SHOWN) == true) return@withTimeoutOrNull false
                        delay(POLL_MS)
                    }
                    true
                } ?: throw SocketTimeoutException()
            log(if (ready) "page ready" else "check still there", began)
            return ready
        }

        private fun log(
            step: String,
            began: Long,
        ) = android.util.Log.i("CultsWeb", "$step in ${System.currentTimeMillis() - began} ms")

        /** Navigates to a download link and returns the file it turns into. */
        suspend fun offer(url: String): ModelFile {
            view.loadUrl(url)
            return withTimeoutOrNull(OFFER_TIMEOUT_MS) {
                while (!offered.isCompleted) {
                    checkAlive()
                    delay(POLL_MS)
                }
                offered.await()
            } ?: throw IOException(AppStrings.get(R.string.cl_cults_no_download_link))
        }

        /** Runs an async script body in the page and returns the object it resolves to. */
        suspend fun run(body: String): JSONObject {
            val began = System.currentTimeMillis()
            eval(
                "window.__sp=null;(async()=>{$JS_ASK $body})()" +
                    ".then(r=>{window.__sp=JSON.stringify(r)},e=>{window.__sp=JSON.stringify({failed:String(e)})});true",
            )
            val text =
                withTimeoutOrNull(SCRIPT_TIMEOUT_MS) {
                    var out: Any? = null
                    while (out !is String) {
                        checkAlive()
                        delay(POLL_MS)
                        out = eval("window.__sp")
                    }
                    out
                } ?: throw SocketTimeoutException()
            log("requests done", began)
            val answer = JSONObject(text as String)
            when (val failed = answer.optString("failed")) {
                "" -> return answer
                "check" -> throw CultsCheckNeeded()
                else -> {
                    android.util.Log.w("CultsWeb", "page request failed: $failed")
                    if (failed == "layout") EventNotifier.trackError("cults_page_changed")
                    throw IOException(AppStrings.get(R.string.cl_network_request_failed))
                }
            }
        }

        private suspend fun eval(script: String): Any? {
            val done = CompletableDeferred<String?>()
            view.evaluateJavascript(script) { done.complete(it) }
            // A dead or replaced page may never answer.
            val raw = withTimeoutOrNull(EVAL_TIMEOUT_MS) { done.await() } ?: return null
            return JSONTokener(raw).nextValue().takeIf { it != JSONObject.NULL }
        }

        fun close() {
            view.stopLoading()
            view.destroy()
        }
    }

    companion object {
        private const val HOST = "https://cults3d.com"
        private const val SIGN_IN_URL = "$HOST/en/users/sign-in"

        /** The site's smallest page, with no scripts of its own: a place to read the others from. */
        private const val READER_URL = "$HOST/robots.txt"

        /** A light page that every signed-in account has; signed out, it leads to the sign-in form. */
        const val ORDERS_URL = "$HOST/en/orders"

        const val LOG_IN_CHOICE_URL = "$HOST/en/log-in-choice"

        private const val CHECK_HOST = "challenges.cloudflare.com"

        private const val POLL_MS = 200L
        private const val PAGE_TIMEOUT_MS = 20_000L
        private const val SCRIPT_TIMEOUT_MS = 45_000L
        private const val OFFER_TIMEOUT_MS = 45_000L
        private const val EVAL_TIMEOUT_MS = 5_000L

        /**
         * An empty answer for pictures and for what a Cults page loads from elsewhere, or null to let it
         * through. Its ads and trackers take most of the loading time, and nobody looks at these pages.
         */
        fun blockedExtra(
            url: String?,
            isImage: Boolean = false,
        ): WebResourceResponse? = if (isExtra(url, isImage)) emptyAnswer() else null

        internal fun isExtra(
            url: String?,
            isImage: Boolean,
        ): Boolean {
            if (url?.startsWith("http") != true) return false
            val uri = runCatching { java.net.URI(url) }.getOrNull()
            // Cults' check has to find everything it asks for, on its own host and on Cults'.
            val host = uri?.host.orEmpty()
            if (host == CHECK_HOST || host.endsWith(".$CHECK_HOST")) return false
            if (!Cults3dApi.isCultsUrl(url)) return true
            return isImage && uri?.path?.startsWith("/cdn-cgi/") != true
        }

        /**
         * An empty answer for the ads on a Cults page the user sees, or null to let the request through.
         * Many of them pose as a Download button, next to the real one or on top of it. Only the ad
         * servers are named here, so payments, videos and the cookie question keep working.
         */
        fun blockedAd(url: String?): WebResourceResponse? = if (isAd(url)) emptyAnswer() else null

        internal fun isAd(url: String?): Boolean {
            val host = runCatching { java.net.URI(url.orEmpty()).host }.getOrNull()?.lowercase() ?: return false
            return AD_HOSTS.any { host == it || host.endsWith(".$it") }
        }

        private fun emptyAnswer() = WebResourceResponse("text/plain", "utf-8", ByteArray(0).inputStream())

        private val AD_HOSTS = listOf("opti-digital.com", "optidigital.com", "doubleclick.net", "googlesyndication.com")

        /** Takes away the boxes Cults keeps free for the ads. */
        const val HIDE_AD_BOXES =
            "if(!window.__noads){window.__noads=new CSSStyleSheet();" +
                "__noads.replaceSync('.cultszone{display:none!important}');" +
                "document.adoptedStyleSheets=[...document.adoptedStyleSheets,__noads]}"

        internal val DOWNLOAD_PATH = Regex("/[a-z]{2}/downloads/\\d+\\?[A-Za-z0-9_=&%.\\-]+")

        /** True on a page Cults itself rendered (or [READER_URL]), false on the check in front of it. */
        const val PAGE_READY =
            "document.contentType==='text/plain'||!!document.querySelector('meta[name=csrf-token]')&&" +
                "(!location.pathname.includes('sign-in')||!!document.querySelector('input[name=\"user[password]\"]'))"

        private const val CHECK_SHOWN = "!!window._cf_chl_opt"

        private const val JS_ASK =
            "const ask=async(u,o)=>{const r=await fetch(u,o);" +
                "if(r.headers.get('cf-mitigated')==='challenge')throw 'check';return r};"

        /**
         * Reads the site's pages into small objects: `list(path)` gives a page of model cards, `model(slug)`
         * one model. When Cults changes its pages this is what breaks, with "cults_page_changed" in the
         * error reports. CultsWeb.swift has the same script.
         */
        private val JS_READ =
            """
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
            """.trimIndent()

        internal fun signInScript(
            email: String,
            password: String,
        ): String =
            """
            if(!location.pathname.includes('sign-in'))return{signedIn:true};
            const pw=document.querySelector('input[name="user[password]"]');
            const b=new URLSearchParams(new FormData(pw.form));
            b.set('user[email]',${JSONObject.quote(email)});
            b.set('user[password]',${JSONObject.quote(password)});
            const r=pw.form.querySelector('input[type=checkbox][name="user[remember_me]"]');
            if(r)b.set(r.name,r.value||'1');
            const c=pw.form.querySelector('[type=submit][name]');
            if(c)b.set(c.name,c.value);
            await ask(pw.form.getAttribute('action')||'/en/users/sign-in',{method:'POST',body:b,redirect:'manual'});
            return{signedIn:(await ask('/en/orders',{redirect:'manual'})).status===200};
            """.trimIndent()

        internal fun freeOrderScript(slug: String): String =
            """
            if(!location.pathname.endsWith('/orders'))return{signedOut:true};
            const f=await ask('/en/free_orders?creation_slug='+encodeURIComponent(${JSONObject.quote(slug)}),
              {method:'POST',headers:{'X-CSRF-Token':document.querySelector('meta[name=csrf-token]').content}});
            if(new URL(f.url).pathname.includes('sign-in'))return{signedOut:true};
            const d=new DOMParser().parseFromString(await f.text(),'text/html');
            const l=[...new Set([...d.querySelectorAll('a[href*="/downloads/"]')].map(a=>a.getAttribute('href')))]
              .filter(h=>/^\/[a-z]{2}\/downloads\/\d+\?/.test(h));
            return{link:l.find(h=>h.includes('creation='))||(l.length===1?l[0]:'')};
            """.trimIndent()

        /**
         * Reads the signed-in user's likes and collections from their Cults3D account pages.
         * Runs on `/en/orders`, discovers the user's `/users/<handle>` path from the signed-in
         * navigation chrome, then extracts cards (`article.crea`) from likes and collections.
         */
        private val SAVED_MODELS_SCRIPT =
            """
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
            """.trimIndent()
    }
}
