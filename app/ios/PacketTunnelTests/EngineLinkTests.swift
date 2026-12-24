import XCTest

/// The messages between the app and the extension (EngineLink), and what else the two share.
final class EngineLinkTests: XCTestCase {
  private let queue = DispatchQueue(label: "test.link")
  private lazy var link = EngineLink(queue: queue)
  private let frame = Data([103, 0, 80])

  /// Sends a message and returns the reply, or nil when none has come within `time`.
  private func message(_ data: Data, for time: TimeInterval = 1, then: () -> Void = {}) -> Data? {
    let replied = DispatchSemaphore(value: 0)
    var reply: Data?
    queue.sync { link.message(data) { reply = $0; replied.signal() } }
    then()
    return replied.wait(timeout: .now() + time) == .success ? reply : nil
  }

  private func attach() throws -> Data {
    let token = try XCTUnwrap(message(Data([1])))
    XCTAssertEqual(token.count, 4)
    return token
  }

  private func emit(_ frame: Data) { queue.sync { link.emit(frame) } }

  func testAPollIsAnsweredWhenTheEngineSaysSomething() throws {
    let token = try attach()
    let poll = Data([3]) + token + Data([0, 0, 0, 0])
    XCTAssertNil(message(poll, for: 0.2), "nothing to say yet")
    XCTAssertEqual(message(poll) { emit(frame) }, Data([1, 0, 0, 0, 1, 0, 0, 0, 3]) + frame)
  }

  func testABatchComesAgainUntilTheAppHasIt() throws {
    let token = try attach()
    emit(frame)
    emit(Data([7]))
    let first = Data([1, 0, 0, 0, 1, 0, 0, 0, 3]) + frame + Data([0, 0, 0, 1, 7])
    XCTAssertEqual(message(Data([3]) + token + Data([0, 0, 0, 0])), first)
    emit(Data([8]))
    XCTAssertEqual(message(Data([3]) + token + Data([0, 0, 0, 0])), first, "the reply was lost")
    XCTAssertEqual(message(Data([3]) + token + Data([0, 0, 0, 1])), Data([1, 0, 0, 0, 2, 0, 0, 0, 1, 8]))
  }

  func testAnOldTokenIsRefused() throws {
    let old = try attach()
    let poll = Data([3]) + old + Data([0, 0, 0, 0])
    XCTAssertEqual(message(poll) { _ = try? attach() }, Data([0]), "a second attach ends the first one's poll")
    XCTAssertEqual(message(poll), Data([0]))
    XCTAssertEqual(message(Data([2]) + old + frame), Data([0]))
    XCTAssertEqual(message(Data()), Data([0]))
  }

  func testAnAppThatStopsAskingHasToAttachAgain() throws {
    let token = try attach()
    for _ in 0..<9 { emit(Data(count: 64 * 1024)) }
    XCTAssertEqual(message(Data([3]) + token + Data([0, 0, 0, 0])), Data([0]))
  }

  func testThePortOfAVpnEvent() throws {
    XCTAssertEqual(EngineLink.vpnPort(try vector("vpn 1")), 5353)
    XCTAssertEqual(EngineLink.vpnPort(frame), 80)
    XCTAssertNil(EngineLink.vpnPort(try vector("vpn.start 1")))
    XCTAssertNil(EngineLink.vpnPort(Data([103, 0])))
  }

  func testWhatTheAppSavesIsWhatTheExtensionReads() throws {
    let start = TunnelStart(frames: [frame, Data()], domains: ["photos.example"])
    try TunnelStart(frames: [], domains: []).save()
    try start.save()
    XCTAssertEqual(try TunnelStart.load(), start)
  }

  func testAForwardedQueryIsAnsweredUnderItsOwnId() throws {
    let port: UInt16 = 45399
    let forwarder = try XCTUnwrap(DnsForwarder(port: port) { query in Data([9, 9]) + query.dropFirst(2) + Data([1]) })
    let fd = socket(AF_INET, SOCK_DGRAM, 0)
    defer { close(fd) }
    var wait = timeval(tv_sec: 5, tv_usec: 0)
    setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = port.bigEndian
    address.sin_addr.s_addr = UInt32(INADDR_LOOPBACK).bigEndian
    withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        XCTAssertEqual(connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)), 0)
      }
    }
    let query = [UInt8](1...12)
    XCTAssertEqual(send(fd, query, query.count, 0), 12)
    var answer = [UInt8](repeating: 0, count: 64)
    XCTAssertEqual(recv(fd, &answer, 64, 0), 13)
    XCTAssertEqual(Array(answer.prefix(13)), query + [1])
    withExtendedLifetime(forwarder) {}
  }
}
