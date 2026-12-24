import NetworkExtension

/// VPN mode on iOS (docs/architecture.md, VPN mode): the same engine as the app's, on Bare Kit and without Flutter, with
/// the network stack in front of it. iOS starts it for the app's switch and for the one in its own settings, so it starts
/// from what the app saved (TunnelStart) and does not need the app.
final class PacketTunnelProvider: NEPacketTunnelProvider {
  enum Failure: Error { case engineDown, noAnswer }

  private let queue = DispatchQueue(label: "holebridge.tunnel")
  private lazy var link = EngineLink(queue: queue)
  private lazy var stack = Stack(flow: packetFlow, queue: queue)
  private var dns: DnsForwarder?
  private var domains: [String] = []

  /// Called once with the result of the start.
  private var started: ((Error?) -> Void)?

  /// The app: this extension is in its PlugIns folder.
  private var app: URL { Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent() }

  override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
    queue.async { [self] in
      started = completionHandler
      do {
        let start = try TunnelStart.load()
        domains = start.domains
        dns = DnsForwarder()
        link.onPort = { [weak self] in self?.reach($0) }
        link.onExit = { [weak self] in self?.end(Failure.engineDown) }
        guard link.start(app: app, frames: start.frames) else { throw Failure.engineDown }
        queue.asyncAfter(deadline: .now() + 20) { [weak self] in
          if self?.started != nil { self?.end(Failure.noAnswer) }
        }
      } catch {
        end(error)
      }
    }
  }

  override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
    queue.async { [self] in
      close()
      completionHandler()
    }
  }

  /// The app's messages: those of EngineLink, and one byte 4 after the app saved a new TunnelStart.
  override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
    queue.async { [self] in
      guard messageData == Data([4]) else { return link.message(messageData) { completionHandler?($0) } }
      completionHandler?(Data([1]))
      guard let start = try? TunnelStart.load(), start.domains != domains else { return }
      domains = start.domains
      setTunnelNetworkSettings(makeSettings(originDomains: domains), completionHandler: nil)
    }
  }

  /// The engine's front listens on `port`: the first time the tunnel comes up, later the stack moves there.
  private func reach(_ port: Int) {
    guard started != nil else { return run(port) }
    setTunnelNetworkSettings(makeSettings(originDomains: domains)) { [self] error in
      queue.async { [self] in
        if let error { return end(error) }
        run(port)
        started?(nil)
        started = nil
      }
    }
  }

  private var port = 0

  private func run(_ port: Int) {
    if port == self.port { return }
    do {
      try stack.start(port: port)
      self.port = port
    } catch {
      end(error)
    }
  }

  /// Ends a tunnel that cannot go on. The error is a code, with no key, name or address in it.
  private func end(_ error: Error) {
    close()
    if let started {
      self.started = nil
      started(error)
    } else {
      cancelTunnelWithError(error)
    }
  }

  private func close() {
    link.stop()
    stack.stop()
    dns = nil
    port = 0
  }
}
