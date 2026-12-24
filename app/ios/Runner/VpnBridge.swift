import Flutter
import NetworkExtension

/// VPN mode on the "holebridge/vpn" channel, as VpnChannel.kt answers it on Android (docs/architecture.md, VPN mode). It
/// installs, starts and stops the packet tunnel extension, saves what the extension starts from, and passes the app's
/// messages to it (EngineLink). Nothing here logs an argument: they hold keys.
@MainActor
final class VpnBridge {
  private enum Failure: Error { case arguments, notInstalled, notRunning, notStarted }

  private var manager: NETunnelProviderManager?

  init(messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "holebridge/vpn", binaryMessenger: messenger)
    channel.setMethodCallHandler { call, result in
      Task { @MainActor in
        do {
          result(try await self.answer(call))
        } catch {
          // The kind of the error only.
          result(FlutterError(code: "vpn", message: "\((error as NSError).domain) \((error as NSError).code)", details: nil))
        }
      }
    }
  }

  private func answer(_ call: FlutterMethodCall) async throws -> Any? {
    switch call.method {
    case "prepare": return try await prepare()
    case "dnsServers": return ["127.0.0.1:\(TunnelStart.dnsPort)"]
    case "save": try save(call.arguments)
    case "start": try await start()
    case "stop": try await stop()
    case "status":
      let manager = try await installed()
      return ["consent": manager != nil, "running": manager?.connection.status == .connected]
    case "message": return try await message(call.arguments)
    default: return FlutterMethodNotImplemented
    }
    return nil
  }

  /// The tunnel in iOS's settings, or nil when the user has not allowed one, or has removed it there. Also nil where the
  /// app cannot read those settings, as in the simulator.
  private func installed() async throws -> NETunnelProviderManager? {
    do {
      manager = try await NETunnelProviderManager.loadAllFromPreferences().first
    } catch NEVPNError.configurationReadWriteFailed {
      manager = nil
    }
    return manager
  }

  /// Installs the tunnel, or turns it on again after another VPN app took its place. The first time, iOS asks the user.
  /// False when the user refuses.
  private func prepare() async throws -> Bool {
    let manager = try await installed() ?? NETunnelProviderManager()
    let tunnel = NETunnelProviderProtocol()
    tunnel.providerBundleIdentifier = "\(Bundle.main.bundleIdentifier ?? "").PacketTunnel"
    tunnel.serverAddress = "HoleBridge" // iOS wants one and shows it. There is no server: the hosts are found by key.
    manager.protocolConfiguration = tunnel
    manager.localizedDescription = "HoleBridge"
    manager.isEnabled = true
    do {
      try await manager.saveToPreferences()
    } catch NEVPNError.configurationReadWriteFailed {
      return false
    }
    // A manager that was just saved starts only after it is loaded again.
    try await manager.loadFromPreferences()
    self.manager = manager
    return true
  }

  private func save(_ arguments: Any?) throws {
    guard let map = arguments as? [String: Any], let domains = map["domains"] as? [String],
      let frames = map["frames"] as? [FlutterStandardTypedData]
    else { throw Failure.arguments }
    try TunnelStart(frames: frames.map(\.data), domains: domains).save()
    if let session, session.status == .connected { try session.sendProviderMessage(Data([4])) }
  }

  private var session: NETunnelProviderSession? { manager?.connection as? NETunnelProviderSession }

  /// Returns when the tunnel is up. The extension gives up by itself after 20 s (PacketTunnelProvider).
  private func start() async throws {
    guard let session else { throw Failure.notInstalled }
    if session.status == .connected { return }
    try session.startTunnel()
    // A start that failed is disconnected again. In the first second the status may still be the one from before.
    if try await wait(seconds: 30, until: { $0 == .connected || ($1 > 1 && ($0 == .disconnected || $0 == .invalid)) })
      != .connected
    {
      session.stopTunnel()
      throw Failure.notStarted
    }
  }

  private func stop() async throws {
    session?.stopTunnel()
    _ = try await wait(seconds: 10, until: { status, _ in status == .disconnected || status == .invalid })
  }

  /// Looks at the status ten times a second until `done`, which also gets the seconds so far. Returns the last status.
  private func wait(seconds: Double, until done: (NEVPNStatus, Double) -> Bool) async throws -> NEVPNStatus {
    let begin = Date()
    while true {
      let status = session?.status ?? .invalid
      let past = Date().timeIntervalSince(begin)
      if done(status, past) || past > seconds { return status }
      try await Task.sleep(nanoseconds: 100_000_000)
    }
  }

  /// Sends the app's message to the extension and returns the reply, or nil when there was none.
  private func message(_ arguments: Any?) async throws -> Any? {
    guard let data = (arguments as? FlutterStandardTypedData)?.data else { throw Failure.arguments }
    guard let session, session.status == .connected else { throw Failure.notRunning }
    let reply = try await withCheckedThrowingContinuation { (done: CheckedContinuation<Data?, Error>) in
      do {
        try session.sendProviderMessage(data) { done.resume(returning: $0) }
      } catch {
        done.resume(throwing: error)
      }
    }
    return reply.map { FlutterStandardTypedData(bytes: $0) }
  }
}
