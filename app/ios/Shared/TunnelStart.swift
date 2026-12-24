import Foundation
import Security

/// What the packet tunnel needs to start without the app: the engine requests to send (docs/architecture.md, VPN mode),
/// which hold the keys, and the hostnames in the services' origins. The app writes it and the extension reads it, in the
/// keychain group only these two share. Never logged.
struct TunnelStart: Codable, Equatable {
  /// One request each, as spec/ipc.md frames them.
  var frames: [Data]
  var domains: [String]

  /// The port of 127.0.0.1 on which the extension answers the DNS queries the engine forwards (DnsForwarder). The app
  /// names it in vpn.start, before the extension runs, so it is fixed.
  static let dnsPort: UInt16 = 45353

  enum Failure: Error { case keychain(OSStatus) }

  private static var item: [CFString: Any] {
    [
      kSecClass: kSecClassGenericPassword,
      kSecAttrService: "holebridge.tunnel",
      kSecAttrAccount: "start",
      kSecAttrAccessGroup: Bundle.main.object(forInfoDictionaryKey: "HoleBridgeKeychainGroup") as? String ?? "",
      kSecUseDataProtectionKeychain: true,
    ]
  }

  func save() throws {
    let value = try PropertyListEncoder().encode(self)
    var status = SecItemUpdate(Self.item as CFDictionary, [kSecValueData: value] as CFDictionary)
    if status == errSecItemNotFound {
      // iOS can start the tunnel while the phone is locked, so the item is readable from the first unlock on.
      var added = Self.item
      added[kSecValueData] = value
      added[kSecAttrAccessible] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
      status = SecItemAdd(added as CFDictionary, nil)
    }
    if status != errSecSuccess { throw Failure.keychain(status) }
  }

  static func load() throws -> TunnelStart {
    var query = item
    query[kSecReturnData] = true
    var found: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &found)
    guard status == errSecSuccess, let value = found as? Data else { throw Failure.keychain(status) }
    return try PropertyListDecoder().decode(TunnelStart.self, from: value)
  }
}
