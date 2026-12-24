import Foundation
import HoleBridgeTun
import NetworkExtension

/// The packets of the tunnel. NEPacketTunnelFlow is the real one; the tests have their own.
protocol PacketFlow: AnyObject {
  func readPackets(completionHandler: @escaping @Sendable ([Data], [NSNumber]) -> Void)
  @discardableResult func writePackets(_ packets: [Data], withProtocols protocols: [NSNumber]) -> Bool
}

extension NEPacketTunnelFlow: PacketFlow {}

/// The network stack of VPN mode (app/native), between the tunnel's packets and the engine's SOCKS5 front.
///
/// The stack wants a utun socket, where each packet follows its 4-byte address family. NEPacketTunnelFlow has no public
/// one, so a pair of datagram sockets stands in for it: the stack has one end, and this class moves the packets between
/// the other end and the flow. Call everything on `queue`.
final class Stack: @unchecked Sendable {
  static let mtu = 1500

  enum Failure: Error { case system(Int32) }

  private let flow: PacketFlow
  private let queue: DispatchQueue
  private var stackEnd: Int32 = -1
  private var ourEnd: Int32 = -1
  private var source: DispatchSourceRead?

  init(flow: PacketFlow, queue: DispatchQueue) {
    self.flow = flow
    self.queue = queue
  }

  /// Starts the stack on the front's port, or moves it there.
  func start(port: Int) throws {
    if source == nil { try open() }
    holebridge_tun_stop()
    let result = holebridge_tun_start(stackEnd, Int32(port), Int32(Self.mtu))
    if result != 0 { throw Failure.system(-result) }
  }

  func stop() {
    guard let source else { return }
    holebridge_tun_stop()
    self.source = nil
    let ends = [stackEnd, ourEnd]
    source.setCancelHandler { ends.forEach { close($0) } }
    source.cancel()
  }

  private func open() throws {
    var ends: [Int32] = [-1, -1]
    guard socketpair(AF_UNIX, SOCK_DGRAM, 0, &ends) == 0 else { throw Failure.system(errno) }
    var size: Int32 = 256 * 1024
    for end in ends {
      setsockopt(end, SOL_SOCKET, SO_SNDBUF, &size, socklen_t(MemoryLayout<Int32>.size))
      setsockopt(end, SOL_SOCKET, SO_RCVBUF, &size, socklen_t(MemoryLayout<Int32>.size))
    }
    (stackEnd, ourEnd) = (ends[0], ends[1])
    _ = fcntl(ourEnd, F_SETFL, O_NONBLOCK)
    let source = DispatchSource.makeReadSource(fileDescriptor: ourEnd, queue: queue)
    source.setEventHandler { [weak self] in self?.fromStack() }
    self.source = source
    source.resume()
    toStack()
  }

  /// Hands the packets the stack has written to the flow.
  private func fromStack() {
    var buffer = [UInt8](repeating: 0, count: 4 + Self.mtu)
    var packets: [Data] = []
    while packets.count < 64 {
      let length = recv(ourEnd, &buffer, buffer.count, 0)
      if length <= 4 { break }
      // The stack also announces itself with IPv6 packets, and the tunnel is IPv4 only.
      if buffer[4] >> 4 == 4 { packets.append(Data(buffer[4..<length])) }
    }
    if packets.isEmpty { return }
    flow.writePackets(packets, withProtocols: packets.map { _ in NSNumber(value: AF_INET) })
  }

  /// Gives the stack the flow's packets, for as long as it runs.
  private func toStack() {
    flow.readPackets { [weak self] packets, _ in
      guard let self else { return }
      self.queue.async {
        guard self.source != nil else { return }
        packets.filter { ($0.first ?? 0) >> 4 == 4 }.forEach(self.send)
        self.toStack()
      }
    }
  }

  private func send(_ packet: Data) {
    var framed = withUnsafeBytes(of: UInt32(AF_INET).bigEndian) { Data($0) }
    framed.append(packet)
    // A full socket means the stack is busy. Waiting a little slows the sender down; after 10 ms the packet is lost, as
    // on any network, and TCP sends it again.
    for _ in 0..<20 {
      let sent = framed.withUnsafeBytes { Darwin.send(ourEnd, $0.baseAddress, $0.count, 0) }
      if sent >= 0 || (errno != ENOBUFS && errno != EAGAIN) { return }
      usleep(500)
    }
  }
}
