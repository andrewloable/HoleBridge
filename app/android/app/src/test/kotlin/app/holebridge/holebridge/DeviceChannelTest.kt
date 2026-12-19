package app.holebridge.holebridge

import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.junit.Assert.assertEquals
import org.junit.Test

class DeviceChannelTest {

    @Test
    fun isTvAnswersTrueWhenTheDeviceIsATelevision() {
        val result = FakeResult()

        DeviceChannel { true }.onMethodCall(MethodCall("isTv", null), result)

        assertEquals(listOf<Any?>(true), result.successValues)
        assertEquals(0, result.errorCodes.size)
    }

    @Test
    fun isTvAnswersFalseWhenTheDeviceIsNotATelevision() {
        val result = FakeResult()

        DeviceChannel { false }.onMethodCall(MethodCall("isTv", null), result)

        assertEquals(listOf<Any?>(false), result.successValues)
        assertEquals(0, result.errorCodes.size)
    }

    @Test
    fun anotherMethodIsNotImplemented() {
        val result = FakeResult()

        DeviceChannel { true }.onMethodCall(MethodCall("other", null), result)

        assertEquals(1, result.notImplementedCount)
        assertEquals(0, result.successValues.size)
        assertEquals(0, result.errorCodes.size)
    }

    /** Like Flutter's reply: a second success or error call throws, as DartMessenger does. */
    private class FakeResult : MethodChannel.Result {
        val successValues = mutableListOf<Any?>()
        val errorCodes = mutableListOf<String>()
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
            reply { errorCodes += errorCode }
        }

        override fun notImplemented() {
            reply { notImplementedCount++ }
        }
    }
}
