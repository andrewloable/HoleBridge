import Foundation

/// The engine of VPN mode and the app's line to it (docs/architecture.md, VPN mode, iOS).
///
/// The app talks to this engine as it does to its own, in the frames of spec/ipc.md. iOS lets an app send its extension a
/// message and get one reply, so the app sends its frames as messages and keeps one message open that the extension
/// answers when the engine has something to say. Each message starts with one byte:
///
/// - attach (1): the app starts to listen. The reply is a token of 4 bytes, for the messages below. What was waiting for
///   an earlier listener is dropped.
/// - send (2): token, frame. The reply is one byte, 1.
/// - poll (3): token, and the number (4 bytes) of the last batch that arrived. The reply is 1, a batch number, and frames,
///   each after its length (4 bytes). It has no frames after 10 s of silence. A batch comes again until the app has named
///   its number, so a reply that iOS loses while the app sleeps costs nothing.
///
/// A send or poll with an old token gets one byte, 0: the app attaches again. Numbers are big-endian. Call everything on
/// `queue`; nothing here logs a frame.
final class EngineLink {
  /// The port of the engine's SOCKS5 front, from each vpn event.
  var onPort: ((Int) -> Void)?

  /// The engine ended by itself.
  var onExit: (() -> Void)?

  private let queue: DispatchQueue
  private var worklet: EngineWorklet?
  private var received = Data()
  private var token: UInt32 = 0
  private var waiting: [Data] = []
  private var batch: (number: UInt32, frames: [Data]) = (0, [])
  private var poll: (reply: (Data) -> Void, timeout: DispatchWorkItem)?

  /// Frames wait for the app only up to this size. Past it the app is gone or asleep: they are dropped, and it attaches
  /// again when it wakes.
  private static let waitingLimit = 512 * 1024
  private static let pollTime: TimeInterval = 10
  private static let gone = Data([0])

  init(queue: DispatchQueue) {
    self.queue = queue
  }

  /// Starts the engine of the app at `app` and sends it `frames`.
  func start(app: URL, frames: [Data]) -> Bool {
    let frameworks = app.appendingPathComponent("Frameworks")
    let bundle = frameworks.appendingPathComponent("App.framework/flutter_assets/assets/engine_mobile.bundle")
    worklet = EngineWorklet(frameworks: frameworks, bundle: bundle, queue: queue) { [weak self] in self?.receive($0) }
    frames.forEach(send)
    return worklet != nil
  }

  func stop() {
    worklet?.stop()
    worklet = nil
    detach()
  }

  /// Answers one message of the app. A message that is none of these gets the reply of an old token.
  func message(_ data: Data, reply: @escaping (Data) -> Void) {
    let bytes = Data(data)
    if bytes.first == 1 {
      detach()
      token = UInt32.random(in: 1...UInt32.max)
      return reply(Self.number(token))
    }
    guard token != 0, bytes.count >= 5, Self.number(bytes, at: 1) == token else { return reply(Self.gone) }
    switch bytes[0] {
    case 2:
      send(bytes.dropFirst(5))
      reply(Data([1]))
    case 3 where bytes.count == 9:
      if Self.number(bytes, at: 5) == batch.number { batch.frames = [] }
      answerPoll()
      let timeout = DispatchWorkItem { [weak self] in self?.answerPoll() }
      poll = (reply, timeout)
      queue.asyncAfter(deadline: .now() + Self.pollTime, execute: timeout)
      deliver()
    default:
      reply(Self.gone)
    }
  }

  private func send(_ frame: Data) {
    worklet?.write(Self.number(UInt32(frame.count)) + frame)
  }

  /// Takes the engine's bytes: frames, each after its length.
  private func receive(_ data: Data?) {
    guard let data else {
      worklet = nil
      detach()
      onExit?()
      return
    }
    received.append(data)
    while received.count >= 4 {
      let size = Int(Self.number(received, at: 0))
      guard received.count >= 4 + size else { break }
      let frame = received.dropFirst(4).prefix(size)
      received = Data(received.dropFirst(4 + size))
      emit(Data(frame))
    }
  }

  /// Passes a frame of the engine on: to the tunnel when it is the vpn event, and to the app when it listens.
  func emit(_ frame: Data) {
    if let port = Self.vpnPort(frame) { onPort?(port) }
    guard token != 0 else { return }
    waiting.append(frame)
    if waiting.reduce(0, { $0 + $1.count }) > Self.waitingLimit { return detach() }
    deliver()
  }

  /// Answers the open poll when there is something to say.
  private func deliver() {
    if poll == nil || (batch.frames.isEmpty && waiting.isEmpty) { return }
    if batch.frames.isEmpty {
      batch = (batch.number &+ 1, waiting)
      waiting = []
    }
    answerPoll()
  }

  private func answerPoll() {
    guard let (reply, timeout) = poll else { return }
    poll = nil
    timeout.cancel()
    reply(batch.frames.reduce(Data([1]) + Self.number(batch.number)) { $0 + Self.number(UInt32($1.count)) + $1 })
  }

  /// The app no longer listens.
  private func detach() {
    token = 0
    waiting = []
    batch = (0, [])
    guard let (reply, timeout) = poll else { return }
    poll = nil
    timeout.cancel()
    reply(Self.gone)
  }

  /// The port in a vpn event (spec/ipc.md: type 103, id 0, then the port), or nil for any other frame.
  static func vpnPort(_ frame: Data) -> Int? {
    let bytes = [UInt8](frame.prefix(5))
    guard bytes.count >= 3, bytes[0] == 103, bytes[1] == 0 else { return nil }
    if bytes[2] < 0xfd { return Int(bytes[2]) }
    guard bytes[2] == 0xfd, bytes.count == 5 else { return nil }
    return Int(bytes[3]) | Int(bytes[4]) << 8
  }

  private static func number(_ value: UInt32) -> Data {
    withUnsafeBytes(of: value.bigEndian) { Data($0) }
  }

  private static func number(_ data: Data, at offset: Int) -> UInt32 {
    data.dropFirst(offset).prefix(4).reduce(0) { $0 << 8 | UInt32($1) }
  }
}
