package app.holebridge.holebridge.webview

import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class WebViewShimChannelTest {

    @Test
    fun k1ProbesAnswerWhatOpsAnswers() {
        for (answer in listOf(true, false)) {
            val ops = FakeOps(available = answer, multiProfile = !answer)
            val available = call(ops, "isWebViewAvailable")
            val multi = call(ops, "isMultiProfileSupported")

            assertEquals(listOf<Any?>(answer), available.successValues)
            assertEquals(listOf<Any?>(!answer), multi.successValues)
        }
    }

    @Test
    fun k2SetProfileTakesAnIntOrLongId() {
        for (id in listOf<Any>(42, 42L)) {
            val ops = FakeOps()
            val result = call(ops, "setProfile", mapOf("id" to id, "name" to "hb-abc"))

            assertEquals(listOf("setProfile:42:hb-abc"), ops.calls)
            assertEquals(listOf<Any?>(null), result.successValues)
        }
    }

    @Test
    fun k3BadSetProfileArgumentsAreRefusedWithoutCallingOps() {
        val bad = listOf(
            mapOf("name" to "hb-abc"),
            mapOf("id" to "42", "name" to "hb-abc"),
            mapOf("id" to 42),
            mapOf("id" to 42, "name" to ""),
            mapOf("id" to 42, "name" to "Default"),
            mapOf("id" to 42, "name" to "hb abc"),
            mapOf("id" to 42, "name" to "a".repeat(65)),
            null,
        )
        for (arguments in bad) {
            val ops = FakeOps()
            val result = call(ops, "setProfile", arguments)

            assertEquals("arguments $arguments", listOf("BAD_ARGUMENT"), result.errorCodes)
            assertEquals("arguments $arguments", emptyList<String>(), ops.calls)
        }
        val ops = FakeOps()
        call(ops, "setProfile", mapOf("id" to 42, "name" to "a".repeat(64)))
        assertEquals("64 characters are allowed", 1, ops.calls.size)
    }

    @Test
    fun k4OpsExceptionsMapToFixedErrorCodes() {
        val cases = mapOf(
            IllegalStateException("hb-abc") to "PROFILE_REFUSED",
            UnsupportedOperationException("hb-abc") to "MULTI_PROFILE_UNSUPPORTED",
            NoSuchElementException("hb-abc") to "NO_SUCH_WEBVIEW",
        )
        for ((thrown, code) in cases) {
            val result = call(FakeOps(throwOnSetProfile = thrown), "setProfile", mapOf("id" to 42, "name" to "hb-abc"))

            assertEquals(listOf(code), result.errorCodes)
            assertFalse(result.errorMessages.single().orEmpty().contains("hb-abc"))
            assertFalse(result.errorMessages.single().orEmpty().contains("42"))
        }
        val tap = call(FakeOps(throwOnTap = NoSuchElementException()), "tap", mapOf("id" to 42, "x" to 25.0, "y" to 50.0))
        assertEquals(listOf("NO_SUCH_WEBVIEW"), tap.errorCodes)
    }

    @Test
    fun k5TapPassesTheIdAndPosition() {
        val ops = FakeOps()
        val result = call(ops, "tap", mapOf("id" to 42, "x" to 25.0, "y" to 50.0))

        assertEquals(listOf("tap:42:25.0,50.0"), ops.calls)
        assertEquals(listOf<Any?>(null), result.successValues)

        for (arguments in listOf(
            mapOf("x" to 25.0, "y" to 50.0),
            mapOf("id" to 42, "y" to 50.0),
            mapOf("id" to 42, "x" to "25", "y" to 50.0),
            mapOf("id" to 42, "x" to 25.0),
        )) {
            val refused = FakeOps()
            assertEquals("arguments $arguments", listOf("BAD_ARGUMENT"), call(refused, "tap", arguments).errorCodes)
            assertTrue(refused.calls.isEmpty())
        }
    }

    @Test
    fun k5bWheelPassesTheIdPositionAndDistance() {
        val good = mapOf("id" to 42, "x" to 25.0, "y" to 50.0, "dy" to -30.0)
        val ops = FakeOps()
        val result = call(ops, "wheel", good)

        assertEquals(listOf("wheel:42:25.0,50.0:-30.0"), ops.calls)
        assertEquals(listOf<Any?>(null), result.successValues)

        for (missing in good.keys) {
            val refused = FakeOps()
            assertEquals("without $missing", listOf("BAD_ARGUMENT"), call(refused, "wheel", good - missing).errorCodes)
            assertTrue(refused.calls.isEmpty())
        }
        val gone = call(FakeOps(throwOnTap = NoSuchElementException()), "wheel", good)
        assertEquals(listOf("NO_SUCH_WEBVIEW"), gone.errorCodes)
    }

    @Test
    fun k6DeleteProfileAnswersOpsAndOtherMethodsAreNotImplemented() {
        for (answer in listOf(true, false)) {
            val ops = FakeOps(deleted = answer)
            val result = call(ops, "deleteProfile", mapOf("name" to "hb-abc"))

            assertEquals(listOf<Any?>(answer), result.successValues)
            assertEquals(listOf("deleteProfile:hb-abc"), ops.calls)
        }
        val bad = call(FakeOps(), "deleteProfile", mapOf("name" to "Default"))
        assertEquals(listOf("BAD_ARGUMENT"), bad.errorCodes)

        val other = call(FakeOps(), "other")
        assertEquals(1, other.notImplementedCount)
    }

    private fun call(ops: WebViewOps, method: String, arguments: Any? = null): FakeResult =
        FakeResult().also { WebViewShimChannel(ops).onMethodCall(MethodCall(method, arguments), it) }

    private class FakeOps(
        val available: Boolean = true,
        val multiProfile: Boolean = true,
        val deleted: Boolean = true,
        val throwOnSetProfile: RuntimeException? = null,
        val throwOnTap: RuntimeException? = null,
    ) : WebViewOps {
        val calls = mutableListOf<String>()

        override fun isWebViewAvailable() = available

        override fun isMultiProfileSupported() = multiProfile

        override fun setProfile(webViewId: Long, profileName: String) {
            throwOnSetProfile?.let { throw it }
            calls += "setProfile:$webViewId:$profileName"
        }

        override fun deleteProfile(profileName: String): Boolean {
            calls += "deleteProfile:$profileName"
            return deleted
        }

        override fun tap(webViewId: Long, x: Float, y: Float) {
            throwOnTap?.let { throw it }
            calls += "tap:$webViewId:$x,$y"
        }

        override fun wheel(webViewId: Long, x: Float, y: Float, dy: Float) {
            throwOnTap?.let { throw it }
            calls += "wheel:$webViewId:$x,$y:$dy"
        }
    }

    /** Like Flutter's reply: a second success or error call throws, as DartMessenger does (from DeviceChannelTest). */
    private class FakeResult : MethodChannel.Result {
        val successValues = mutableListOf<Any?>()
        val errorCodes = mutableListOf<String>()
        val errorMessages = mutableListOf<String?>()
        var notImplementedCount = 0
        private var answered = false

        private fun reply(record: () -> Unit) {
            if (answered) throw IllegalStateException("Reply already submitted")
            answered = true
            record()
        }

        override fun success(result: Any?) {
            reply { successValues += result }
        }

        override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
            reply {
                errorCodes += errorCode
                errorMessages += errorMessage
            }
        }

        override fun notImplemented() {
            reply { notImplementedCount++ }
        }
    }
}
