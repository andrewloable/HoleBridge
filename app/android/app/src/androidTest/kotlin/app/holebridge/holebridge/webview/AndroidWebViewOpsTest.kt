package app.holebridge.holebridge.webview

import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.LinearLayout
import androidx.test.platform.app.InstrumentationRegistry
import androidx.test.rule.ActivityTestRule
import androidx.test.runner.AndroidJUnit4
import androidx.webkit.WebViewCompat
import androidx.webkit.WebViewFeature
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assume.assumeTrue
import org.junit.Before
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith

/**
 * AndroidWebViewOps on a real WebView (HoleBridge-hb5.8.37): profiles keep cookies apart, setProfile refuses a
 * WebView that already did something, and the tap is a trusted click. Needs a WebView with MULTI_PROFILE; the
 * profile tests are skipped without it.
 */
// AndroidJUnit4 and ActivityTestRule are the deprecated runner and rules ones: the versions the debug classpath
// allows (see app/build.gradle.kts).
@Suppress("DEPRECATION")
@RunWith(AndroidJUnit4::class)
class AndroidWebViewOpsTest {
    @get:Rule
    val rule = ActivityTestRule(WebViewTestActivity::class.java)

    private val webViews = mutableMapOf<Long, WebView>()
    private lateinit var ops: AndroidWebViewOps

    @Before
    fun setUp() {
        ops = AndroidWebViewOps(InstrumentationRegistry.getInstrumentation().targetContext) { webViews[it] }
    }

    @After
    fun tearDown() {
        onMain { webViews.values.forEach { it.destroy() } }
    }

    /** A new WebView attached to the activity, under [id]; nothing else is done with it. */
    private fun attach(id: Long): WebView {
        lateinit var webView: WebView
        onMain {
            val activity = rule.activity
            webView = WebView(activity)
            activity.root.addView(webView, LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, 0, 1f))
            webViews[id] = webView
        }
        InstrumentationRegistry.getInstrumentation().waitForIdleSync()
        return webView
    }

    /** Runs [block] on the main thread; its exceptions and failed assertions reach the test. */
    private fun onMain(block: () -> Unit) = rule.runOnUiThread { block() }

    private fun assumeProfiles() = assumeTrue(WebViewFeature.isFeatureSupported(WebViewFeature.MULTI_PROFILE))

    @Test
    fun i1Probes() {
        onMain {
            assertTrue(ops.isWebViewAvailable())
            assertEquals(WebViewFeature.isFeatureSupported(WebViewFeature.MULTI_PROFILE), ops.isMultiProfileSupported())
        }
    }

    @Test
    fun i2ProfilesKeepCookiesApart() {
        assumeProfiles()
        val a = attach(1)
        val b = attach(2)
        onMain {
            ops.setProfile(1, "hb-a")
            ops.setProfile(2, "hb-b")
            val url = "http://127.0.0.1:8080/"
            WebViewCompat.getProfile(a).cookieManager.setCookie(url, "k=1")
            assertTrue(WebViewCompat.getProfile(a).cookieManager.getCookie(url).orEmpty().contains("k=1"))
            assertTrue(WebViewCompat.getProfile(b).cookieManager.getCookie(url).isNullOrEmpty())
        }
    }

    @Test
    fun i3AnotherProfileIsRefused() {
        assumeProfiles()
        attach(1)
        onMain { ops.setProfile(1, "hb-a") }
        // Seen on WebView 149 (Android 15 emulator, 2026-12-19): the same name again is accepted as a no-op, though
        // the androidx docs say any second call throws. Only another name is refused.
        onMain { ops.setProfile(1, "hb-a") }
        onMain { assertThrows<IllegalStateException>("second setProfile, other name") { ops.setProfile(1, "hb-b") } }
    }

    @Test
    fun i3SetProfileAfterALoadIsRefused() {
        assumeProfiles()
        val loaded = attach(2)
        val finished = CountDownLatch(1)
        onMain {
            loaded.webViewClient = object : WebViewClient() {
                override fun onPageFinished(view: WebView, url: String?) = finished.countDown()
            }
            loaded.loadUrl("about:blank")
        }
        assertTrue(finished.await(10, TimeUnit.SECONDS))
        onMain { assertThrows<IllegalStateException>("setProfile after a load") { ops.setProfile(2, "hb-b") } }
    }

    @Test
    fun i4TapIsATrustedClick() {
        assumeProfiles()
        val webView = attach(1)
        val finished = CountDownLatch(1)
        onMain {
            ops.setProfile(1, "hb-tap")
            @Suppress("SetJavaScriptEnabled") // the test page's click handler
            webView.settings.javaScriptEnabled = true
            webView.webViewClient = object : WebViewClient() {
                override fun onPageFinished(view: WebView, url: String?) = finished.countDown()
            }
            webView.loadDataWithBaseURL(
                "http://127.0.0.1:8080/",
                "<html><body style='margin:0'><button style='width:100vw;height:100vh' " +
                    "onclick='document.title=String(event.isTrusted)'>tap</button></body></html>",
                "text/html",
                "utf-8",
                null,
            )
        }
        assertTrue(finished.await(10, TimeUnit.SECONDS))
        onMain { ops.tap(1, webView.width / 2f, webView.height / 2f) }

        var title = ""
        val deadline = System.currentTimeMillis() + 5_000
        while (title != "\"true\"" && System.currentTimeMillis() < deadline) {
            val read = CountDownLatch(1)
            onMain { webView.evaluateJavascript("document.title") { title = it; read.countDown() } }
            read.await(2, TimeUnit.SECONDS)
            if (title != "\"true\"") Thread.sleep(100)
        }
        assertEquals("\"true\"", title)
    }

    /** The numbers [script] answers, read until [done] accepts them or 5 s have passed. */
    private fun poll(webView: WebView, script: String, done: (Double) -> Boolean): Double {
        var value = Double.NaN
        val deadline = System.currentTimeMillis() + 5_000
        while (!done(value) && System.currentTimeMillis() < deadline) {
            val read = CountDownLatch(1)
            onMain { webView.evaluateJavascript(script) { value = it.toDoubleOrNull() ?: Double.NaN; read.countDown() } }
            read.await(2, TimeUnit.SECONDS)
            if (!done(value)) Thread.sleep(100)
        }
        return value
    }

    /** A wheel at the top of the page leaves no debt to pay back, and over a scrolling panel it scrolls the panel. */
    @Test
    fun i4bWheelStopsAtTheTopAndScrollsAnInnerPanel() {
        val webView = attach(1)
        val finished = CountDownLatch(1)
        onMain {
            @Suppress("SetJavaScriptEnabled") // the test reads the scroll positions
            webView.settings.javaScriptEnabled = true
            webView.webViewClient = object : WebViewClient() {
                override fun onPageFinished(view: WebView, url: String?) = finished.countDown()
            }
            webView.loadDataWithBaseURL(
                "http://127.0.0.1:8080/",
                "<html><body style='margin:0'><div id='p' style='height:50vh;overflow:auto'>" +
                    "<div style='height:5000px'></div></div><div style='height:5000px'></div></body></html>",
                "text/html",
                "utf-8",
                null,
            )
        }
        assertTrue(finished.await(10, TimeUnit.SECONDS))
        val x = webView.width / 2f
        val low = webView.height * 0.75f

        // A page takes no wheel before its first frame, so the first one is repeated until it scrolls.
        var tries = 0
        while (poll(webView, "scrollY") { !it.isNaN() } == 0.0 && tries++ < 50) {
            onMain { ops.wheel(1, x, low, 200f) }
            Thread.sleep(100)
        }
        repeat(60) { onMain { ops.wheel(1, x, low, -200f) } }
        assertEquals("back at the top", 0.0, poll(webView, "scrollY") { it == 0.0 }, 0.0)

        repeat(20) { onMain { ops.wheel(1, x, low, -200f) } }
        onMain { ops.wheel(1, x, low, 200f) }
        val step = 200 / webView.resources.displayMetrics.density.toDouble()
        assertEquals("the page scrolls down at once", step, poll(webView, "scrollY") { it >= step - 1 }, 1.0)
        assertEquals("the panel is not under the pointer", 0.0, poll(webView, "p.scrollTop") { !it.isNaN() }, 0.0)

        repeat(5) { onMain { ops.wheel(1, x, low, -200f) } }
        assertEquals("back at the top again", 0.0, poll(webView, "scrollY") { it == 0.0 }, 0.0)
        onMain { ops.wheel(1, x, webView.height * 0.25f, 200f) }
        assertEquals("the panel scrolls", step, poll(webView, "p.scrollTop") { it >= step - 1 }, 1.0)
    }

    @Test
    fun i5DeleteProfileInUseAnswersFalse() {
        assumeProfiles()
        attach(1)
        onMain {
            ops.setProfile(1, "hb-live")
            assertFalse(ops.deleteProfile("hb-live"))
        }
    }

    /**
     * I6: the calls webview_flutter_android 4.14.1's AndroidWebViewController constructor makes on its WebView
     * (android_webview_controller.dart, the seven WebSettings setters and setWebChromeClient) do not stop a later
     * setProfile, which PluginWebView makes on the first load.
     */
    @Test
    fun i6SetProfileAfterThePluginControllerConstructor() {
        assumeProfiles()
        val webView = attach(1)
        onMain {
            webView.settings.domStorageEnabled = true
            webView.settings.javaScriptCanOpenWindowsAutomatically = true
            webView.settings.setSupportMultipleWindows(true)
            webView.settings.loadWithOverviewMode = true
            webView.settings.useWideViewPort = false
            webView.settings.displayZoomControls = false
            webView.settings.builtInZoomControls = true
            webView.webChromeClient = android.webkit.WebChromeClient()
        }
        onMain {
            ops.setProfile(1, "hb-plugin")
            assertEquals("hb-plugin", WebViewCompat.getProfile(webView).name)
        }
    }

    private inline fun <reified T : Throwable> assertThrows(what: String, block: () -> Unit) {
        try {
            block()
        } catch (e: Throwable) {
            assertTrue("$what: expected ${T::class.java.simpleName}, got ${e::class.java.simpleName}", e is T)
            return
        }
        throw AssertionError("$what: expected ${T::class.java.simpleName}, nothing was thrown")
    }
}
