import AVFoundation
import Flutter
import UIKit

/// The camera view of Scan QR (docs/decisions.md D43): the platform view "holebridge/qr_scanner", drawn and read by
/// AVFoundation. Each view has the channel "holebridge/qr_scanner_<view id>". Dart calls start on it; the view answers
/// with code (the text of a code it read), denied (no camera permission) or failed (no camera, or it could not open).
///
/// The text of a code is a secret, since a key link carries the application key: it is never logged.
class QrScannerFactory: NSObject, FlutterPlatformViewFactory {
  private let messenger: FlutterBinaryMessenger

  init(messenger: FlutterBinaryMessenger) {
    self.messenger = messenger
  }

  func create(withFrame frame: CGRect, viewIdentifier viewId: Int64, arguments args: Any?) -> FlutterPlatformView {
    QrScannerView(FlutterMethodChannel(name: "holebridge/qr_scanner_\(viewId)", binaryMessenger: messenger))
  }
}

private class PreviewView: UIView {
  override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }

  var camera: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }

  /// Turns the picture with the screen.
  override func layoutSubviews() {
    super.layoutSubviews()
    guard let screen = window?.windowScene?.interfaceOrientation, let connection = camera.connection,
      connection.isVideoOrientationSupported,
      let orientation = AVCaptureVideoOrientation(rawValue: screen.rawValue)
    else { return }
    connection.videoOrientation = orientation
  }
}

private class QrScannerView: NSObject, FlutterPlatformView, AVCaptureMetadataOutputObjectsDelegate {
  private let channel: FlutterMethodChannel
  private let preview = PreviewView()
  private let session = AVCaptureSession()

  /// Starting and stopping the camera blocks, so it runs here.
  private let work = DispatchQueue(label: "tech.loable.holebridge.qr-scanner")

  init(_ channel: FlutterMethodChannel) {
    self.channel = channel
    super.init()
    channel.setMethodCallHandler { [weak self] call, result in
      guard call.method == "start" else { return result(FlutterMethodNotImplemented) }
      result(nil)
      AVCaptureDevice.requestAccess(for: .video) { granted in
        DispatchQueue.main.async { granted ? self?.open() : self?.tell("denied") }
      }
    }
  }

  deinit {
    channel.setMethodCallHandler(nil)
    let session = session
    work.async { session.stopRunning() }
  }

  func view() -> UIView { preview }

  private func open() {
    let output = AVCaptureMetadataOutput()
    guard
      let camera = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
        ?? AVCaptureDevice.default(for: .video),
      let input = try? AVCaptureDeviceInput(device: camera),
      session.canAddInput(input), session.canAddOutput(output)
    else { return tell("failed") }
    session.addInput(input)
    session.addOutput(output)
    // The types can be set only once the output belongs to a session with a camera.
    guard output.availableMetadataObjectTypes.contains(.qr) else { return tell("failed") }
    output.metadataObjectTypes = [.qr]
    output.setMetadataObjectsDelegate(self, queue: .main)
    preview.camera.videoGravity = .resizeAspectFill
    preview.camera.session = session
    preview.setNeedsLayout()
    let session = session
    work.async { session.startRunning() }
  }

  func metadataOutput(
    _ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject], from connection: AVCaptureConnection
  ) {
    guard let text = objects.lazy.compactMap({ ($0 as? AVMetadataMachineReadableCodeObject)?.stringValue }).first
    else { return }
    tell("code", text)
  }

  private func tell(_ event: String, _ text: String? = nil) {
    channel.invokeMethod(event, arguments: text)
  }
}
