package app.holebridge.holebridge.webview

/**
 * What the WebView shim does to the native WebViews of webview_flutter_android (docs/decisions.md D40).
 * [AndroidWebViewOps] implements it over androidx.webkit; the JVM tests implement it as a fake.
 */
interface WebViewOps {
    /** A WebView provider is installed. */
    fun isWebViewAvailable(): Boolean

    /** The WebView supports profiles (WebViewFeature.MULTI_PROFILE). */
    fun isMultiProfileSupported(): Boolean

    /**
     * Puts WebView [webViewId] in the profile [profileName], creating it. Throws IllegalStateException when the
     * WebView already did anything, UnsupportedOperationException without MULTI_PROFILE, NoSuchElementException
     * when there is no such WebView.
     */
    fun setProfile(webViewId: Long, profileName: String)

    /** Deletes the profile [profileName]; false when it is in use, missing or unsupported. */
    fun deleteProfile(profileName: String): Boolean

    /** A trusted tap at ([x], [y]) in WebView [webViewId]'s physical pixels; NoSuchElementException without it. */
    fun tap(webViewId: Long, x: Float, y: Float)

    /**
     * A mouse wheel event at ([x], [y]) in WebView [webViewId] that scrolls what is there by [dy], down when
     * positive, all in physical pixels; NoSuchElementException without it.
     */
    fun wheel(webViewId: Long, x: Float, y: Float, dy: Float)
}
