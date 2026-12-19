package app.holebridge.holebridge

import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * The method channel "holebridge/device". Its method isTv answers whether the device is an Android TV,
 * from [isTelevision]. Any other method is not implemented.
 */
class DeviceChannel(private val isTelevision: () -> Boolean) : MethodChannel.MethodCallHandler {

    /** Registers this handler on the channel [CHANNEL_NAME] of [messenger]. */
    fun attach(messenger: BinaryMessenger) {
        MethodChannel(messenger, CHANNEL_NAME).setMethodCallHandler(this)
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "isTv" -> result.success(isTelevision())
            else -> result.notImplemented()
        }
    }

    companion object {
        const val CHANNEL_NAME = "holebridge/device"
    }
}
