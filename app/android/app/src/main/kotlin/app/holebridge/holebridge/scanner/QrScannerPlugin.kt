package app.holebridge.holebridge.scanner

import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.pm.PackageManager
import android.util.Size
import android.view.View
import androidx.camera.core.CameraSelector
import androidx.camera.core.ImageAnalysis
import androidx.camera.core.ImageProxy
import androidx.camera.core.Preview
import androidx.camera.core.resolutionselector.ResolutionSelector
import androidx.camera.core.resolutionselector.ResolutionStrategy
import androidx.camera.lifecycle.ProcessCameraProvider
import androidx.camera.view.PreviewView
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import androidx.lifecycle.LifecycleOwner
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.PluginRegistry
import io.flutter.plugin.common.StandardMessageCodec
import io.flutter.plugin.platform.PlatformView
import io.flutter.plugin.platform.PlatformViewFactory
import java.util.concurrent.Executors

/**
 * The camera view of Scan QR (docs/decisions.md D43): the platform view "holebridge/qr_scanner", drawn by CameraX and
 * read by ZXing. Each view has the channel "holebridge/qr_scanner_<view id>". Dart calls start on it; the view answers
 * with code (the text of a code it read), denied (no camera permission) or failed (no camera, or it could not open).
 *
 * The text of a code is a secret, since a key link carries the application key: it is never logged.
 */
class QrScannerPlugin : FlutterPlugin, ActivityAware, PluginRegistry.RequestPermissionsResultListener {
    private var activity: ActivityPluginBinding? = null

    /** The views waiting for the user's answer to the permission prompt. */
    private val waiting = mutableListOf<(Boolean) -> Unit>()

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        binding.platformViewRegistry.registerViewFactory(
            "holebridge/qr_scanner",
            object : PlatformViewFactory(StandardMessageCodec.INSTANCE) {
                override fun create(context: Context, viewId: Int, args: Any?): PlatformView =
                    QrScannerView(context, MethodChannel(binding.binaryMessenger, "holebridge/qr_scanner_$viewId"))
            },
        )
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) = Unit

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        activity = binding
        binding.addRequestPermissionsResultListener(this)
    }

    override fun onDetachedFromActivity() {
        activity?.removeRequestPermissionsResultListener(this)
        activity = null
        waiting.clear()
    }

    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) = onAttachedToActivity(binding)

    override fun onDetachedFromActivityForConfigChanges() = onDetachedFromActivity()

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<String>, results: IntArray): Boolean {
        if (requestCode != REQUEST_CODE) return false
        val granted = results.firstOrNull() == PackageManager.PERMISSION_GRANTED
        val asked = waiting.toList()
        waiting.clear()
        asked.forEach { it(granted) }
        return true
    }

    /** Calls [then] with whether the app may use the camera, after asking the user when it has to. */
    private fun askForCamera(activity: Activity, then: (Boolean) -> Unit) {
        if (ContextCompat.checkSelfPermission(activity, Manifest.permission.CAMERA) == PackageManager.PERMISSION_GRANTED) {
            return then(true)
        }
        waiting += then
        if (waiting.size == 1) ActivityCompat.requestPermissions(activity, arrayOf(Manifest.permission.CAMERA), REQUEST_CODE)
    }

    private inner class QrScannerView(context: Context, private val channel: MethodChannel) : PlatformView {
        // COMPATIBLE draws into a TextureView, which Flutter can compose; the default SurfaceView it cannot.
        private val preview = PreviewView(context).apply { implementationMode = PreviewView.ImplementationMode.COMPATIBLE }
        private val decoder = QrDecoder()
        private val frames = Executors.newSingleThreadExecutor()
        private var close: () -> Unit = {}
        private var disposed = false

        init {
            channel.setMethodCallHandler { call, result ->
                if (call.method != "start") return@setMethodCallHandler result.notImplemented()
                result.success(null)
                start()
            }
        }

        override fun getView(): View = preview

        override fun dispose() {
            disposed = true
            channel.setMethodCallHandler(null)
            close()
            frames.shutdown()
        }

        private fun start() {
            val owner = activity?.activity ?: return tell("failed")
            askForCamera(owner) { granted -> if (granted) open(owner) else tell("denied") }
        }

        private fun open(owner: Activity) {
            if (disposed) return
            val pending = ProcessCameraProvider.getInstance(owner)
            pending.addListener({
                if (disposed) return@addListener
                try {
                    val cameras = pending.get()
                    val shown = Preview.Builder().build().also { it.surfaceProvider = preview.surfaceProvider }
                    val read = ImageAnalysis.Builder()
                        .setBackpressureStrategy(ImageAnalysis.STRATEGY_KEEP_ONLY_LATEST)
                        .setResolutionSelector(FRAME_SIZE)
                        .build()
                        .also { it.setAnalyzer(frames, ::read) }
                    val back = CameraSelector.DEFAULT_BACK_CAMERA
                    val camera = if (cameras.hasCamera(back)) back else CameraSelector.DEFAULT_FRONT_CAMERA
                    // The activity's lifecycle closes the camera while the app is in the background.
                    cameras.bindToLifecycle(owner as LifecycleOwner, camera, shown, read)
                    close = { cameras.unbind(shown, read) }
                } catch (_: Exception) {
                    // No camera, or another app holds it.
                    tell("failed")
                }
            }, ContextCompat.getMainExecutor(owner))
        }

        /** Runs on the [frames] thread, for one frame at a time. */
        private fun read(frame: ImageProxy) = frame.use {
            val plane = it.planes[0]
            val luma = ByteArray(plane.buffer.remaining()).also(plane.buffer::get)
            val text = decoder.decode(luma, plane.rowStride, it.width, it.height) ?: return@use
            preview.post { tell("code", text) }
            Unit
        }

        private fun tell(event: String, text: String? = null) {
            if (!disposed) channel.invokeMethod(event, text)
        }
    }

    private companion object {
        const val REQUEST_CODE = 0x4851

        /** A key link is a code of about 45 modules a side: 720 lines read it across a desk. */
        val FRAME_SIZE: ResolutionSelector = ResolutionSelector.Builder()
            .setResolutionStrategy(
                ResolutionStrategy(Size(1280, 720), ResolutionStrategy.FALLBACK_RULE_CLOSEST_LOWER_THEN_HIGHER),
            )
            .build()
    }
}
