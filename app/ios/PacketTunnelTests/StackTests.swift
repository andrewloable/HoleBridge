import XCTest

/// The tunnel's packets, for a test: it delivers some and gets what the stack writes.
final class FakeFlow: PacketFlow {
  private let lock = NSLock()
  private var reader: (([Data], [NSNumber]) -> Void)?
  var onWrite: (([Data]) -> Void)?

  func readPackets(completionHandler: @escaping @Sendable ([Data], [NSNumber]) -> Void) {
    lock.withLock { reader = completionHandler }
  }

  func writePackets(_ packets: [Data], withProtocols protocols: [NSNumber]) -> Bool {
    XCTAssertEqual(protocols, packets.map { _ in NSNumber(value: AF_INET) })
    onWrite?(packets)
    return true
  }

  func deliver(_ packet: Data) {
    let reader = lock.withLock { self.reader }
    reader?([packet], [NSNumber(value: AF_INET)])
  }
}

/// The frame with this name in spec/vectors/ipc.json.
func vector(_ name: String) throws -> Data {
  struct Vectors: Decodable {
    struct Vector: Decodable { let name: String; let hex: String }
    let vectors: [Vector]
  }
  let file = try XCTUnwrap(Bundle(for: StackTests.self).url(forResource: "ipc", withExtension: "json"))
  let vectors = try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: file)).vectors
  let hex = Array(try XCTUnwrap(vectors.first { $0.name == name }).hex.utf8)
  return Data(stride(from: 0, to: hex.count, by: 2).map { UInt8(String(decoding: hex[$0..<$0 + 2], as: UTF8.self), radix: 16)! })
}

/// The real engine and the real network stack, as the extension runs them, with the packets faked. The engine gets the
/// frames of the shared vectors: a test network of documentation addresses, so nothing reaches the internet, a host that
/// nobody answers for, and its two services.
final class StackTests: XCTestCase {
  private let queue = DispatchQueue(label: "test.tunnel")
  private let flow = FakeFlow()
  private lazy var link = EngineLink(queue: queue)
  private lazy var stack = Stack(flow: flow, queue: queue)

  override func setUpWithError() throws {
    let up = expectation(description: "the vpn event")
    up.assertForOverFulfill = false
    link.onPort = { [stack] port in
      Self.start(stack, port)
      up.fulfill()
    }
    let frames = try ["testnet 1", "connect 1", "vpn.start 1"].map(vector)
    XCTAssertTrue(queue.sync { link.start(app: Bundle.main.bundleURL, frames: frames) })
    wait(for: [up], timeout: 20)
  }

  override func tearDown() {
    queue.sync {
      link.stop()
      stack.stop()
    }
  }

  func testAServiceNameIsAnsweredWithItsAddress() throws {
    XCTAssertEqual(try ask("web.living-room.internal"), [198, 18, 0, 10])
    XCTAssertEqual(try ask("ssh.living-room.internal"), [198, 18, 0, 11])
  }

  func testTheStackMovesToAnotherStart() throws {
    try queue.sync {
      stack.stop()
      let again = Stack(flow: flow, queue: queue)
      stack = again
      link.onPort = { Self.start(again, $0) }
      link.emit(try vector("vpn 1")) // a port nobody listens on
      var send = Data([2])
      link.message(Data([1])) { send += $0 }
      link.message(send + (try vector("vpn.start 1"))) { XCTAssertEqual($0, Data([1])) }
    }
    XCTAssertEqual(try ask("web.living-room.internal"), [198, 18, 0, 10])
  }

  private static func start(_ stack: Stack, _ port: Int) {
    do { try stack.start(port: port) } catch { XCTFail("the stack did not start: \(error)") }
  }

  /// Sends a DNS query as a packet and returns the address in the answer packet. A lost packet is sent again.
  private func ask(_ name: String) throws -> [UInt8] {
    let answered = expectation(description: "the answer for \(name)")
    answered.assertForOverFulfill = false
    var answer = Data()
    flow.onWrite = { packets in
      answer = packets[0]
      answered.fulfill()
    }
    let query = Self.query(name)
    for attempt in 0..<10 { queue.asyncAfter(deadline: .now() + .milliseconds(500 * attempt)) { [flow] in flow.deliver(query) } }
    wait(for: [answered], timeout: 10)
    queue.sync { flow.onWrite = nil }
    let packet = [UInt8](answer)
    if packet.count < 44 { return packet }
    XCTAssertEqual(Array(packet[12..<20]), [198, 18, 0, 1, 198, 18, 255, 254], "from the DNS address to the device")
    XCTAssertEqual(Array(packet[20..<24]), [0, 53, 0xc3, 0x50], "between the ports of the query")
    XCTAssertEqual(Array(packet[28..<30]), [0x12, 0x34], "with the id of the query")
    return Array(packet.suffix(4))
  }

  /// An IPv4 packet with a UDP datagram from the device to 198.18.0.1:53: the query for the A record of `name`.
  private static func query(_ name: String) -> Data {
    let labels = name.split(separator: ".").flatMap { [UInt8($0.utf8.count)] + Array($0.utf8) }
    let dns: [UInt8] = [0x12, 0x34, 1, 0, 0, 1, 0, 0, 0, 0, 0, 0] + labels + [0, 0, 1, 0, 1]
    let udpSize = UInt8(8 + dns.count)
    let udp: [UInt8] = [0xc3, 0x50, 0, 53, 0, udpSize, 0, 0] + dns
    var ip: [UInt8] = [0x45, 0, 0, 20 + udpSize, 0, 1, 0, 0, 64, 17, 0, 0, 198, 18, 255, 254, 198, 18, 0, 1]
    var sum = stride(from: 0, to: 20, by: 2).reduce(UInt32(0)) { $0 + UInt32(ip[$1]) << 8 + UInt32(ip[$1 + 1]) }
    while sum > 0xffff { sum = sum & 0xffff + sum >> 16 }
    (ip[10], ip[11]) = (UInt8(~sum >> 8 & 0xff), UInt8(~sum & 0xff))
    return Data(ip + udp)
  }
}
