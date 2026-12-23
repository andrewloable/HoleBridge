package app.holebridge.holebridge.webview

import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugins.webviewflutter.WebViewFlutterAndroidExternalApi

/**
 * The app's WebView shim (docs/decisions.md D40): the "holebridge/webview" channel over the native WebViews of
 * webview_flutter_android, found through its documented WebViewFlutterAndroidExternalApi. Add it after the
 * generated plugins, so the registry already holds WebViewFlutterPlugin.
 */
class WebViewShimPlugin : FlutterPlugin {
    private var channel: MethodChannel? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        val ops = AndroidWebViewOps(binding.applicationContext) { id ->
            WebViewFlutterAndroidExternalApi.getWebView(binding, id)
        }
        channel = WebViewShimChannel(ops).attach(binding.binaryMessenger)
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel?.setMethodCallHandler(null)
        channel = null
    }
}
