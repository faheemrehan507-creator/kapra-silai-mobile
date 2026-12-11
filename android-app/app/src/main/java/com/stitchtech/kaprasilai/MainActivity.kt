package com.stitchtech.kaprasilai

import android.annotation.SuppressLint
import android.content.ActivityNotFoundException
import android.content.Intent
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.net.Uri
import android.os.Bundle
import android.webkit.WebChromeClient
import android.webkit.WebResourceError
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebSettings
import android.webkit.WebView
import android.webkit.WebViewClient
import androidx.activity.OnBackPressedCallback
import androidx.activity.enableEdgeToEdge
import androidx.appcompat.app.AppCompatActivity
import androidx.core.view.ViewCompat
import androidx.core.view.WindowInsetsCompat
import java.io.ByteArrayInputStream
import java.io.InputStream

/**
 * Kapra Silai Android app.
 *
 * The app shows the live website https://kaprasilai.pk so the app and the site
 * are always the same. If the phone is offline (or the site can't be reached),
 * it falls back to the copy of the site bundled inside the APK.
 *
 * Links to kaprasilai.pk opened anywhere on the phone (WhatsApp, SMS, browser)
 * open straight in this app thanks to Android App Links (see AndroidManifest.xml
 * and /.well-known/assetlinks.json on the website).
 */
class MainActivity : AppCompatActivity() {
    private lateinit var webView: WebView
    private var showingOfflineCopy = false

    companion object {
        private const val LIVE_HOST = "kaprasilai.pk"
        private const val LIVE_URL = "https://kaprasilai.pk/?apk=1"
        private const val OFFLINE_HOST = "appassets.kaprasilai.pk"
        private const val OFFLINE_URL = "https://appassets.kaprasilai.pk/index.html?apk=1"
    }

    private fun isOurHost(host: String?): Boolean {
        if (host == null) return false
        return host == LIVE_HOST || host == "www.$LIVE_HOST" || host == OFFLINE_HOST
    }

    private fun openAppAssetStream(): InputStream {
        val candidates = listOf("kapra_silai_app.html", "index.html")
        for (name in candidates) {
            try {
                return assets.open(name)
            } catch (_: Exception) {}
        }
        val fallback = """
            <!DOCTYPE html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1"></head>
            <body style="background:#0f172a;color:#fff;font-family:sans-serif;padding:24px;text-align:center;">
            <h3>Kapra Silai</h3>
            <p>No internet connection. Please connect and try again.</p>
            <p><a href="$LIVE_URL" style="color:#fbbf24;">Retry</a></p>
            </body></html>
        """.trimIndent()
        return ByteArrayInputStream(fallback.toByteArray(Charsets.UTF_8))
    }

    private fun isOnline(): Boolean {
        val cm = getSystemService(CONNECTIVITY_SERVICE) as? ConnectivityManager ?: return true
        val caps = cm.getNetworkCapabilities(cm.activeNetwork) ?: return false
        return caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
    }

    /** Turns an incoming kaprasilai.pk link into the URL the WebView should open. */
    private fun urlFromIntent(intent: Intent?): String? {
        val data: Uri = intent?.data ?: return null
        if (data.scheme != "https" && data.scheme != "http") return null
        if (!isOurHost(data.host) || data.host == OFFLINE_HOST) return null
        val builder = data.buildUpon().scheme("https").authority(LIVE_HOST)
        if (data.getQueryParameter("apk") == null) builder.appendQueryParameter("apk", "1")
        return builder.build().toString()
    }

    private fun loadStartPage(url: String?) {
        if (isOnline()) {
            showingOfflineCopy = false
            webView.loadUrl(url ?: LIVE_URL)
        } else {
            showOfflineCopy()
        }
    }

    private fun showOfflineCopy() {
        showingOfflineCopy = true
        webView.loadUrl(OFFLINE_URL)
    }

    private fun openOutside(uri: Uri): Boolean {
        return try {
            startActivity(Intent(Intent.ACTION_VIEW, uri).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
            true
        } catch (_: ActivityNotFoundException) {
            false
        }
    }

    @SuppressLint("SetJavaScriptEnabled")
    override fun onCreate(savedInstanceState: Bundle?) {
        // Apps targeting Android 15+ are drawn edge-to-edge; pad the WebView so
        // content is not hidden behind the status bar, navigation bar or keyboard.
        enableEdgeToEdge()
        super.onCreate(savedInstanceState)
        webView = WebView(this)
        setContentView(webView)
        ViewCompat.setOnApplyWindowInsetsListener(webView) { v, insets ->
            val bars = insets.getInsets(
                WindowInsetsCompat.Type.systemBars() or
                    WindowInsetsCompat.Type.displayCutout() or
                    WindowInsetsCompat.Type.ime()
            )
            v.setPadding(bars.left, bars.top, bars.right, bars.bottom)
            WindowInsetsCompat.CONSUMED
        }

        // Android 16 (targetSdk 36) no longer calls onBackPressed(); use the dispatcher.
        onBackPressedDispatcher.addCallback(this, object : OnBackPressedCallback(true) {
            override fun handleOnBackPressed() {
                if (webView.canGoBack()) {
                    webView.goBack()
                } else {
                    isEnabled = false
                    onBackPressedDispatcher.onBackPressed()
                    isEnabled = true
                }
            }
        })

        val s: WebSettings = webView.settings
        s.javaScriptEnabled = true
        s.domStorageEnabled = true
        s.databaseEnabled = true
        s.allowFileAccess = false
        s.allowContentAccess = false
        s.loadWithOverviewMode = false
        s.useWideViewPort = false
        s.mixedContentMode = WebSettings.MIXED_CONTENT_COMPATIBILITY_MODE
        // Lets the website know it is running inside the Kapra Silai app.
        s.userAgentString = s.userAgentString + " KapraSilaiApp/" + BuildConfig.VERSION_NAME

        webView.webViewClient = object : WebViewClient() {
            override fun shouldInterceptRequest(
                view: WebView?,
                request: WebResourceRequest?
            ): WebResourceResponse? {
                val url = request?.url?.toString() ?: return null
                if (url.startsWith("https://$OFFLINE_HOST/")) {
                    return WebResourceResponse(
                        "text/html",
                        "UTF-8",
                        200,
                        "OK",
                        mapOf("Access-Control-Allow-Origin" to "*", "Cache-Control" to "no-store"),
                        openAppAssetStream()
                    )
                }
                return super.shouldInterceptRequest(view, request)
            }

            override fun shouldOverrideUrlLoading(view: WebView?, request: WebResourceRequest?): Boolean {
                val uri = request?.url ?: return false
                val scheme = uri.scheme ?: return false
                // Our own site stays inside the app.
                if ((scheme == "https" || scheme == "http") && isOurHost(uri.host)) return false
                // WhatsApp, phone calls, maps, payment apps, other websites: open the right app.
                if (request?.isForMainFrame == true || scheme !in listOf("http", "https")) {
                    return openOutside(uri)
                }
                return false
            }

            override fun onReceivedError(
                view: WebView?,
                request: WebResourceRequest?,
                error: WebResourceError?
            ) {
                super.onReceivedError(view, request, error)
                // Live site could not be loaded (no internet, DNS, timeout): show the bundled copy.
                if (request?.isForMainFrame == true && !showingOfflineCopy &&
                    request.url?.host != OFFLINE_HOST
                ) {
                    showOfflineCopy()
                }
            }
        }
        webView.webChromeClient = WebChromeClient()

        if (savedInstanceState != null) {
            webView.restoreState(savedInstanceState)
        } else {
            loadStartPage(urlFromIntent(intent))
        }
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        urlFromIntent(intent)?.let { loadStartPage(it) }
    }

    override fun onSaveInstanceState(outState: Bundle) {
        super.onSaveInstanceState(outState)
        webView.saveState(outState)
    }
}
