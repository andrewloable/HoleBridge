package app.holebridge.holebridge.webview

import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * The method channel "holebridge/webview" over [ops] (docs/decisions.md D40): isWebViewAvailable,
 * isMultiProfileSupported, setProfile {id, name}, deleteProfile {name}, tap {id, x, y}, wheel {id, x, y, dy}. Bad
 * arguments answer BAD_ARGUMENT; ops' exceptions map to PROFILE_REFUSED, MULTI_PROFILE_UNSUPPORTED and NO_SUCH_WEBVIEW. Error
 * messages are fixed texts: no profile name, id or coordinate ever goes into one, and nothing is logged.
 */
class WebViewShimChannel(private val ops: WebViewOps) : MethodChannel.MethodCallHandler {

    fun attach(messenger: BinaryMessenger): MethodChannel =
        MethodChannel(messenger, CHANNEL_NAME).also { it.setMethodCallHandler(this) }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        try {
            when (call.method) {
                "isWebViewAvailable" -> result.success(ops.isWebViewAvailable())
                "isMultiProfileSupported" -> result.success(ops.isMultiProfileSupported())
                "setProfile" -> {
                    val id = call.long("id")
                    val name = call.profileName()
                    if (id == null || name == null) return result.badArgument()
                    ops.setProfile(id, name)
                    result.success(null)
                }
                "deleteProfile" -> {
                    val name = call.profileName() ?: return result.badArgument()
                    result.success(ops.deleteProfile(name))
                }
                "tap" -> {
                    val id = call.long("id")
                    val x = call.float("x")
                    val y = call.float("y")
                    if (id == null || x == null || y == null) return result.badArgument()
                    ops.tap(id, x, y)
                    result.success(null)
                }
                "wheel" -> {
                    val id = call.long("id")
                    val x = call.float("x")
                    val y = call.float("y")
                    val dy = call.float("dy")
                    if (id == null || x == null || y == null || dy == null) return result.badArgument()
                    ops.wheel(id, x, y, dy)
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        } catch (e: IllegalStateException) {
            result.error("PROFILE_REFUSED", "the WebView refused the profile", null)
        } catch (e: UnsupportedOperationException) {
            result.error("MULTI_PROFILE_UNSUPPORTED", "this WebView has no profiles", null)
        } catch (e: NoSuchElementException) {
            result.error("NO_SUCH_WEBVIEW", "no such WebView", null)
        }
    }

    private fun MethodChannel.Result.badArgument() = error("BAD_ARGUMENT", "missing or invalid argument", null)

    private fun MethodCall.value(key: String): Any? = (arguments as? Map<*, *>)?.get(key)

    private fun MethodCall.long(key: String): Long? = (value(key) as? Number)?.toLong()

    private fun MethodCall.float(key: String): Float? = (value(key) as? Number)?.toFloat()

    private fun MethodCall.profileName(): String? =
        (value("name") as? String)?.takeIf { PROFILE_NAME.matches(it) && it != "Default" }

    companion object {
        const val CHANNEL_NAME = "holebridge/webview"

        /** The names the app gives profiles ("hb-" and hex); "Default" is the shared store and never accepted. */
        private val PROFILE_NAME = Regex("[A-Za-z0-9_-]{1,64}")
    }
}
