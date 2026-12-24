import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var vpn: VpnBridge?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "QrScanner") {
      registrar.register(QrScannerFactory(messenger: registrar.messenger()), withId: "holebridge/qr_scanner")
    }
    if let registrar = engineBridge.pluginRegistry.registrar(forPlugin: "VpnBridge") {
      vpn = VpnBridge(messenger: registrar.messenger())
    }
  }
}
