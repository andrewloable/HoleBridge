import Cocoa
import FlutterMacOS

@main
class AppDelegate: FlutterAppDelegate {
  /// False, because AppKit also asks this when the window is only hidden, which is what the close button does while the
  /// tray icon is there. MainFlutterWindow ends the app when the window really closes.
  override func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
    return false
  }

  /// A click on the Dock icon brings back the window that the close button hid.
  override func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
    if !flag { mainFlutterWindow?.makeKeyAndOrderFront(nil) }
    return true
  }

  override func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
    return true
  }
}
