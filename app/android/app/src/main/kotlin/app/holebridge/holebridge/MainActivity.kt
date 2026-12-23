package app.holebridge.holebridge

import android.app.Activity
import android.app.UiModeManager
import android.content.Context
import android.content.Intent
import android.content.res.Configuration
import app.holebridge.holebridge.scanner.QrScannerPlugin
import app.holebridge.holebridge.vpn.ActivityVpnHost
import app.holebridge.holebridge.vpn.VpnChannel
import app.holebridge.holebridge.webview.WebViewShimPlugin
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine

class MainActivity : FlutterActivity() {

    /** Answers the consent result once the VPN channel exists. */
    private val vpnHost = ActivityVpnHost(this) { granted -> vpnChannel?.onConsentResult(granted) }

    /** The "holebridge/vpn" channel, created with the Flutter engine. */
    private var vpnChannel: VpnChannel? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        vpnChannel = VpnChannel(vpnHost).also { it.attach(flutterEngine.dartExecutor.binaryMessenger) }
        // The "holebridge/device" channel answers isTv: UiModeManager reports the television mode on Android TV
        // and Google TV. It reads the UI mode only; no permission is needed.
        DeviceChannel {
            (getSystemService(Context.UI_MODE_SERVICE) as UiModeManager).currentModeType ==
                Configuration.UI_MODE_TYPE_TELEVISION
        }.attach(flutterEngine.dartExecutor.binaryMessenger)
        // The "holebridge/webview" shim: per-service WebView profiles and the trusted tap (D40).
        flutterEngine.plugins.add(WebViewShimPlugin())
        // The camera view of Scan QR (D43).
        flutterEngine.plugins.add(QrScannerPlugin())
    }

    @Suppress("DEPRECATION") // onActivityResult: the only result route for a FlutterActivity.
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (requestCode == ActivityVpnHost.REQUEST_CODE) {
            vpnChannel?.onConsentResult(resultCode == Activity.RESULT_OK)
        } else {
            super.onActivityResult(requestCode, resultCode, data)
        }
    }
}
