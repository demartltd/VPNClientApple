import Foundation
#if os(iOS)
import AVFoundation
#endif

/// OpenFlux SOCKS5 in the **host app** via in-process `liboflux` (same idea as Libbox).
/// iOS forbids `posix_spawn` in both the app and Packet Tunnel (EPERM).
enum OpenFluxHostProcess {
  static var isRunning: Bool { OpenFluxNative.isRunning() }
  /// New public carrier IPv4s discovered after SOCKS is up (Telemost ICE / media).
  static var onCarrierIPs: (([String]) -> Void)?

  #if os(iOS)
  private static var player: AVAudioPlayer?
  private static var interruptionObserver: NSObjectProtocol?
  #endif
  private static let stateLock = NSLock()
  private static var carrierIPs = Set<String>()
  private static var watchTask: Task<Void, Never>?
  private static var startTask: Task<Void, Error>?

  static func snapshotCarrierIPs() -> [String] {
    stateLock.lock(); defer { stateLock.unlock() }
    return carrierIPs.sorted()
  }

  /// Start SOCKS from App Group sidecar if present (Control Center / reconnect).
  static func ensureSidecarRunning() async throws {
    guard let cfg = VpnSharedStore.loadOpenFluxSidecar() else { return }
    if isRunning {
      beginBackgroundKeepAlive()
      beginCarrierWatch()
      return
    }
    try await start(link: cfg.link, socksHost: cfg.socksHost, socksPort: cfg.socksPort)
  }

  static func start(link: String, socksHost: String, socksPort: Int) async throws {
    let task: Task<Void, Error> = {
      stateLock.lock()
      defer { stateLock.unlock() }
      if let startTask { return startTask }
      let created = Task.detached(priority: .userInitiated) {
        try await startOnWorker(link: link, socksHost: socksHost, socksPort: socksPort)
      }
      startTask = created
      return created
    }()
    defer {
      stateLock.lock()
      if startTask == task { startTask = nil }
      stateLock.unlock()
    }
    try await task.value
  }

  static func stop() {
    watchTask?.cancel()
    watchTask = nil
    stateLock.lock()
    carrierIPs.removeAll()
    startTask?.cancel()
    startTask = nil
    stateLock.unlock()
    OpenFluxNative.stop()
    endBackgroundKeepAlive()
  }

  private static func startOnWorker(link: String, socksHost: String, socksPort: Int) async throws {
    let decoded = try OpenFluxLink.decode(link)
    let work = try workDir()
    let cookiesURL = work.appendingPathComponent("cookies.json")
    let (host, port) = LoopbackPortWait.normalizedSocks(host: socksHost, port: socksPort)
    let socks = "\(host):\(port)"

    if let err = OpenFluxNative.startClient(
      withTransport: decoded.transport,
      url: decoded.carrierUrl,
      secret: decoded.secret,
      socksHost: host,
      socksPort: Int32(port),
      cookieStore: cookiesURL.path
    ) {
      await dumpCarrierLog()
      throw NSError(
        domain: "OpenFluxHostProcess",
        code: 1,
        userInfo: [NSLocalizedDescriptionKey: err]
      )
    }

    guard await LoopbackPortWait.waitUntilReady(
      host: host,
      port: port,
      timeoutMs: LoopbackPortWait.hostReadyTimeoutMs
    ) else {
      await dumpCarrierLog()
      OpenFluxNative.stop()
      throw NSError(
        domain: "OpenFluxHostProcess",
        code: 2,
        userInfo: [NSLocalizedDescriptionKey: "OpenFlux SOCKS not ready on \(socks)"]
      )
    }
    guard await waitUntilConnected(timeoutMs: LoopbackPortWait.hostConnectedTimeoutMs) else {
      // readLog clears the liboflux buffer — dump before stop() or the WS reason is gone.
      await dumpCarrierLog()
      OpenFluxNative.stop()
      throw NSError(
        domain: "OpenFluxHostProcess",
        code: 3,
        userInfo: [NSLocalizedDescriptionKey: "OpenFlux \(decoded.transport) not connected"]
      )
    }
    await dumpCarrierLog()
    beginBackgroundKeepAlive()
    beginCarrierWatch()
  }

  private static func waitUntilConnected(timeoutMs: UInt64) async -> Bool {
    let deadline = Date().addingTimeInterval(Double(timeoutMs) / 1000)
    while Date() < deadline {
      if OpenFluxNative.isConnected() { return true }
      if !OpenFluxNative.isRunning() { return false }
      try? await Task.sleep(nanoseconds: LoopbackPortWait.pollMs * 1_000_000)
    }
    return OpenFluxNative.isConnected()
  }

  private static func beginCarrierWatch() {
    stateLock.lock()
    let already = watchTask != nil
    stateLock.unlock()
    guard !already else { return }
    let task = Task.detached(priority: .utility) {
      while !Task.isCancelled, OpenFluxNative.isRunning() {
        let fresh = ingestCarrierLog()
        if !fresh.isEmpty { onCarrierIPs?(fresh) }
        try? await Task.sleep(nanoseconds: 2_000_000_000)
      }
      stateLock.lock()
      watchTask = nil
      stateLock.unlock()
    }
    stateLock.lock()
    if watchTask == nil { watchTask = task } else { task.cancel() }
    stateLock.unlock()
  }

  /// Drain liboflux log into the app journal. Call before `stop()` — `readLog` clears the buffer.
  private static func dumpCarrierLog() async {
    guard let log = OpenFluxNative.readLog(), !log.isEmpty else { return }
    let lines = OpenFluxLink.journalLines(in: log)
    if !lines.isEmpty {
      await MainActor.run {
        AppLog.shared.append(contentsOf: lines.map { "[ofx] \($0)" })
      }
    }
    rememberCarrierEndpoints(in: log)
  }

  /// Drain liboflux log, resolve new media/ICE hosts, return newly seen public IPv4s.
  @discardableResult
  private static func ingestCarrierLog() -> [String] {
    guard let log = OpenFluxNative.readLog(), !log.isEmpty else { return [] }
    return rememberCarrierEndpoints(in: log)
  }

  @discardableResult
  private static func rememberCarrierEndpoints(in log: String) -> [String] {
    let parsed = OpenFluxLink.carrierEndpoints(in: log)
    var found = Set(parsed.ips)
    for host in parsed.hosts {
      if let ips = try? UplinkIPv4Resolver.resolve(host) {
        for ip in ips where OpenFluxLink.isPublicIPv4(ip) { found.insert(ip) }
      }
    }
    guard !found.isEmpty else { return [] }
    stateLock.lock()
    let added = found.subtracting(carrierIPs)
    carrierIPs.formUnion(added)
    stateLock.unlock()
    return added.sorted()
  }

  /// iOS: silent audio keeps host (liboflux SOCKS) from suspending while WL runs.
  static func beginBackgroundKeepAlive() {
    #if os(iOS)
    let apply = {
      if let p = player {
        if !p.isPlaying { p.play() }
        return
      }
      do {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, options: [.mixWithOthers])
        try session.setActive(true)
        guard let url = Bundle.main.url(forResource: "silent", withExtension: "wav") else { return }
        let p = try AVAudioPlayer(contentsOf: url)
        p.numberOfLoops = -1
        guard p.play() else { return }
        player = p
        if interruptionObserver == nil {
          interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: session,
            queue: .main
          ) { note in
            guard
              let typeVal = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              AVAudioSession.InterruptionType(rawValue: typeVal) == .ended,
              player != nil
            else { return }
            _ = player?.play()
          }
        }
      } catch {}
    }
    if Thread.isMainThread { apply() } else { DispatchQueue.main.async(execute: apply) }
    #endif
  }

  static func endBackgroundKeepAlive() {
    #if os(iOS)
    let apply = {
      player?.stop()
      player = nil
      if let obs = interruptionObserver {
        NotificationCenter.default.removeObserver(obs)
        interruptionObserver = nil
      }
      try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }
    if Thread.isMainThread { apply() } else { DispatchQueue.main.async(execute: apply) }
    #endif
  }

  private static func workDir() throws -> URL {
    let dir = try VpnAppGroup.sharedDirectoryURL().appendingPathComponent("openflux", isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
  }
}
