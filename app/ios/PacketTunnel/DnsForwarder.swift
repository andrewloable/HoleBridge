import Foundation

/// Takes the DNS queries the engine does not answer itself on a UDP port of 127.0.0.1, asks the network's own servers
/// and sends the answer back, as DnsForwarder.kt does on Android. On iOS these are names below an origin's hostname that
/// no service has. A query without an answer gets no reply. Nothing here logs a name or a query.
final class DnsForwarder {
  private var source: DispatchSourceRead?
  private let answers = OperationQueue()

  /// Returns nil when the port is taken: those names then fail, and everything else works.
  init?(port: UInt16 = TunnelStart.dnsPort, resolve: @escaping (Data) -> Data? = { SystemResolve($0) }) {
    let fd = socket(AF_INET, SOCK_DGRAM, 0)
    guard fd >= 0 else { return nil }
    var address = sockaddr_in()
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = port.bigEndian
    address.sin_addr.s_addr = UInt32(INADDR_LOOPBACK).bigEndian
    let size = socklen_t(MemoryLayout<sockaddr_in>.size)
    let bound = withUnsafePointer(to: &address) {
      $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, size) }
    }
    guard bound == 0 else {
      close(fd)
      return nil
    }
    answers.maxConcurrentOperationCount = 4
    let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .global(qos: .userInitiated))
    source.setEventHandler { [answers] in
      var buffer = [UInt8](repeating: 0, count: 2048)
      var client = sockaddr_storage()
      var clientSize = socklen_t(MemoryLayout<sockaddr_storage>.size)
      let length = withUnsafeMutablePointer(to: &client) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(fd, &buffer, buffer.count, 0, $0, &clientSize) }
      }
      guard length >= 12, answers.operationCount < 64 else { return }
      let query = Data(buffer[..<length])
      answers.addOperation {
        guard var answer = resolve(query), answer.count >= 12 else { return }
        answer.replaceSubrange(answer.startIndex..<answer.startIndex + 2, with: query.prefix(2))
        _ = answer.withUnsafeBytes { bytes in
          withUnsafePointer(to: &client) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
              sendto(fd, bytes.baseAddress, bytes.count, 0, $0, clientSize)
            }
          }
        }
      }
    }
    source.setCancelHandler { [answers] in
      answers.cancelAllOperations()
      answers.addBarrierBlock { close(fd) }
    }
    source.resume()
    self.source = source
  }

  deinit { source?.cancel() }
}
