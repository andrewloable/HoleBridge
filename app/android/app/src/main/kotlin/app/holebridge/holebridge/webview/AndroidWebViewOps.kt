package app.holebridge.holebridge.webview

import android.content.Context
import android.os.SystemClock
import android.view.InputDevice
import android.view.MotionEvent
import android.view.ViewConfiguration
import android.webkit.WebView
import androidx.webkit.ProfileStore
import androidx.webkit.WebViewCompat
import androidx.webkit.WebViewFeature

/**
 * [WebViewOps] over androidx.webkit (docs/decisions.md D40). [webViewOf] finds webview_flutter_android's native
 * WebView for an id. Runs on the main thread, as method-channel handlers do. Never logs.
 */
class AndroidWebViewOps(
    private val context: Context,
    private val webViewOf: (Long) -> WebView?,
) : WebViewOps {

    override fun isWebViewAvailable(): Boolean =
        try {
            WebViewCompat.getCurrentWebViewPackage(context) != null
        } catch (_: Throwable) {
            false
        }

    override fun isMultiProfileSupported(): Boolean =
        try {
            isWebViewAvailable() && WebViewFeature.isFeatureSupported(WebViewFeature.MULTI_PROFILE)
        } catch (_: Throwable) {
            false
        }

    /** WebViewCompat.setProfile must come before anything else is done with the WebView, or it throws. */
    override fun setProfile(webViewId: Long, profileName: String) {
        val webView = webViewOf(webViewId) ?: throw NoSuchElementException()
        if (!WebViewFeature.isFeatureSupported(WebViewFeature.MULTI_PROFILE)) throw UnsupportedOperationException()
        WebViewCompat.setProfile(webView, profileName)
    }

    override fun deleteProfile(profileName: String): Boolean =
        try {
            WebViewFeature.isFeatureSupported(WebViewFeature.MULTI_PROFILE) &&
                ProfileStore.getInstance().deleteProfile(profileName)
        } catch (_: IllegalStateException) {
            false
        } catch (_: IllegalArgumentException) {
            false
        } catch (_: UnsupportedOperationException) {
            false
        }

    /** A down and an up at ([x], [y]) through dispatchTouchEvent, so the page sees a trusted click. */
    override fun tap(webViewId: Long, x: Float, y: Float) {
        val webView = webViewOf(webViewId) ?: throw NoSuchElementException()
        val downTime = SystemClock.uptimeMillis()
        val down = MotionEvent.obtain(downTime, downTime, MotionEvent.ACTION_DOWN, x, y, 0)
        val up = MotionEvent.obtain(downTime, downTime + 50, MotionEvent.ACTION_UP, x, y, 0)
        try {
            down.source = InputDevice.SOURCE_TOUCHSCREEN
            up.source = InputDevice.SOURCE_TOUCHSCREEN
            webView.dispatchTouchEvent(down)
            webView.dispatchTouchEvent(up)
        } finally {
            down.recycle()
            up.recycle()
        }
    }

    /** Not View.scrollBy: it runs past the ends of the page and moves only the outer page, never an inner panel. */
    override fun wheel(webViewId: Long, x: Float, y: Float, dy: Float) {
        val webView = webViewOf(webViewId) ?: throw NoSuchElementException()
        val pointer = MotionEvent.PointerProperties().apply { toolType = MotionEvent.TOOL_TYPE_MOUSE }
        val at = MotionEvent.PointerCoords().apply {
            this.x = x
            this.y = y
            // The axis counts wheel steps, up when positive; the WebView multiplies by the same factor.
            setAxisValue(MotionEvent.AXIS_VSCROLL, -dy / ViewConfiguration.get(webView.context).scaledVerticalScrollFactor)
        }
        val now = SystemClock.uptimeMillis()
        val event = MotionEvent.obtain(
            now, now, MotionEvent.ACTION_SCROLL, 1, arrayOf(pointer), arrayOf(at), 0, 0, 1f, 1f, 0, 0,
            InputDevice.SOURCE_MOUSE, 0,
        )
        try {
            webView.dispatchGenericMotionEvent(event)
        } finally {
            event.recycle()
        }
    }
}
