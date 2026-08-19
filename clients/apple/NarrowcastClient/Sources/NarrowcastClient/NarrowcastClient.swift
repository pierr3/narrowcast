import Foundation
import QuartzCore
import NarrowcastProtocol

// NarrowcastClient is the high-level API consumed by the UI. It owns a
// QUICTransport, performs the auth + Hello handshake, parses inbound
// datagrams into typed Events, and exposes helpers for the commands the
// UI cares about (set freq, set mode, etc).
//
// Internally a single pump consumes transport.inbound — AsyncStream is
// iterable only once, so auth/welcome handshakes are completed by routing
// matched messages to one-shot continuations and forwarding the rest to
// the public events stream.
public actor NarrowcastClient {

    public struct ServerInfo: Sendable, Equatable {
        public let protocolVersion: UInt8
        public let minHz: UInt64
        public let maxHz: UInt64
        public let sampleRate: Float
    }

    public enum Event: Sendable {
        case welcome(ServerInfo)
        /// Opus packet plus its sequence number, when the server sends one.
        /// nil seq means gaps can't be detected, so no FEC recovery downstream.
        case audio(opus: Data, seq: UInt16?)
        case fft(bins: [UInt8])
        case status(smeter: Float, squelch: Float, mode: DemodMode, freq: UInt64, clientCount: UInt8?)
        case loss(LossTracker.Sample)
        /// Measured round-trip time over the full path to the radio.
        case rtt(TimeInterval)
        case unknown(typeByte: UInt8)
        case disconnected
    }

    public enum ConnectError: Error, CustomStringConvertible {
        case authFailed
        case authTimeout
        /// Welcome never arrived. `viaRelay` true → we authenticated with
        /// the relay so it's up; the SDR uplink behind it isn't responding.
        /// `viaRelay` false → direct-Pi mode and the Pi never replied.
        case welcomeTimeout(viaRelay: Bool)
        case transport(Error)

        public var description: String {
            switch self {
            case .authFailed:
                return "Authentication failed"
            case .authTimeout:
                return "Auth timed out — relay didn't reply"
            case .welcomeTimeout(let viaRelay):
                return viaRelay
                    ? "Relay reached, but the radio isn't responding"
                    : "Radio didn't reply"
            case .transport(let e):
                return "Transport: \(e)"
            }
        }
    }

    public struct Config: Sendable {
        public let host: String
        public let port: UInt16
        public let password: String?
        public let mode: QUICTransport.Mode

        public init(host: String, port: UInt16, password: String?, mode: QUICTransport.Mode) {
            self.host = host
            self.port = port
            self.password = password
            self.mode = mode
        }
    }

    private let transport: QUICTransport
    private let password: String?
    private let lossTracker = LossTracker()

    private var eventsContinuation: AsyncStream<Event>.Continuation?
    public let events: AsyncStream<Event>

    private var authWaiter: OneShot<Void>?
    private var welcomeWaiter: OneShot<ServerInfo>?
    private var pumpTask: Task<Void, Never>?
    private var keepaliveTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?

    /// Outstanding ping tokens and when they were sent. Entries are removed on
    /// reply and pruned on timeout, so a lossy link can't grow this forever.
    private var pings: [UInt32: CFTimeInterval] = [:]
    private static let pingInterval: UInt64 = 2_000_000_000
    private static let pingTimeout: CFTimeInterval = 10

    /// Event buffer depth. Bounded, and bounded shallow, for the same reason as
    /// the transport's inbound stream: a buffer converts a consumer stall into
    /// latency plus a catch-up burst, where dropping keeps playback current on a
    /// path that already tolerates loss.
    private static let eventDepth = 16

    public init(config: Config) {
        self.transport = QUICTransport(host: config.host, port: config.port, mode: config.mode)
        self.password = config.password
        var cont: AsyncStream<Event>.Continuation!
        self.events = AsyncStream(bufferingPolicy: .bufferingNewest(Self.eventDepth)) { c in cont = c }
        self.eventsContinuation = cont
    }

    /// Stages the UI surfaces while connect() progresses. Caller passes a
    /// closure that updates a label like "Reaching server…" → "Authenticating…"
    /// so the loading state isn't an opaque "Connecting…" for 8 seconds.
    public typealias StageCallback = @Sendable (String) -> Void

    /// Connect, authenticate (if password set), send Hello, wait for Welcome.
    /// Starts the inbound pump immediately after the transport is ready so
    /// auth/welcome replies are observed via one-shot waiters routed by the
    /// pump (AsyncStream supports only one iterator).
    public func connect(onStage: StageCallback = { _ in }) async throws -> ServerInfo {
        onStage("Reaching server…")
        do {
            try await transport.connect()
        } catch {
            throw ConnectError.transport(error)
        }

        // Pump must be running before we send anything that expects a reply
        // — otherwise the reply could land before we start consuming inbound.
        pumpTask = Task { [weak self] in
            await self?.runPump()
        }

        let viaRelay = (password != nil)

        if let password {
            onStage("Authenticating with relay…")
            let waiter = OneShot<Void>(timeout: 5.0, onTimeout: ConnectError.authTimeout)
            self.authWaiter = waiter
            try await transport.send(ClientMessage.auth(passwordHash: PasswordHash.sha256(password)).encode())
            try await waiter.value
            // AuthOK in hand → relay is up. The next step is reaching the
            // SDR uplink behind it; calling that out helps the user tell
            // "relay is fine but my radio's offline" from "relay is dead".
            onStage("Relay connected. Reaching radio…")
        } else {
            onStage("Reaching radio…")
        }

        // Welcome is fanned out from the Pi via the relay; if the Pi was
        // bouncing or the first Hello was dropped before our client was in
        // the relay's fan-out map, we'd hang. Retry Hello a few times
        // before giving up — the Pi sends Welcome on every Hello received.
        // viaRelay path gets a longer budget: relay reconnects (DNS flake,
        // NAT churn on the Pi side) can take ~30 s before upstream is
        // stable. While upstream is nil the relay silently drops Hellos,
        // so the only thing the client can do is keep poking.
        let welcomeTimeout: TimeInterval = viaRelay ? 25.0 : 8.0
        let welcome = OneShot<ServerInfo>(
            timeout: welcomeTimeout,
            onTimeout: ConnectError.welcomeTimeout(viaRelay: viaRelay)
        )
        self.welcomeWaiter = welcome
        try await transport.send(ClientMessage.hello().encode())

        // Background re-sender; cancels if Welcome arrives. Cadence is
        // tuned to the timeout: ~every 1.5 s for the whole budget so a
        // late-arriving upstream still gets a Hello in flight.
        let retryCount = viaRelay ? 15 : 4
        let retry = Task { [weak self] in
            for _ in 0..<retryCount {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                if Task.isCancelled { return }
                guard let self else { return }
                if await self.welcomeWaiter == nil { return }
                NSLog("[narrowcast] no welcome — resending Hello")
                try? await self.transport.send(ClientMessage.hello().encode())
            }
        }

        do {
            let info = try await welcome.value
            retry.cancel()
            // Keepalive starts only after Welcome lands. Doing this earlier
            // could fire a Hello while Apple QUIC was still in handshake
            // settle; Apple's stack occasionally rejects rapid
            // post-handshake sends with EINVAL on the simulator.
            startKeepalive()
            startPinging()
            return info
        } catch {
            retry.cancel()
            throw error
        }
    }

    private func startKeepalive() {
        keepaliveTask?.cancel()
        keepaliveTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                guard let self else { return }
                try? await self.transport.send(ClientMessage.hello().encode())
            }
        }
    }

    /// Round-trip probe every 2 s. Measures the whole path the audio takes —
    /// phone → relay → Pi and back — which is the number that explains a
    /// laggy-feeling stream, unlike a ping to the relay's host.
    private func startPinging() {
        pingTask?.cancel()
        pingTask = Task { [weak self] in
            while !Task.isCancelled {
                guard let self else { return }
                await self.sendPing()
                try? await Task.sleep(nanoseconds: Self.pingInterval)
            }
        }
    }

    private func sendPing() async {
        let token = UInt32.random(in: .min ... .max)
        let now = CACurrentMediaTime()
        pings[token] = now
        // Drop probes that never came back, so loss doesn't leak memory.
        pings = pings.filter { now - $0.value < Self.pingTimeout }
        try? await transport.send(ClientMessage.ping(token: token).encode())
    }

    public func send(_ message: ClientMessage) async throws {
        try await transport.send(message.encode())
    }

    public func close() async {
        keepaliveTask?.cancel()
        keepaliveTask = nil
        pingTask?.cancel()
        pingTask = nil
        pings.removeAll()
        pumpTask?.cancel()
        pumpTask = nil
        await transport.close()
        eventsContinuation?.yield(.disconnected)
        eventsContinuation?.finish()
        eventsContinuation = nil
    }

    // MARK: - Pump

    private func runPump() async {
        for await datagram in transport.inbound {
            guard let msg = ServerMessage.decode(datagram) else {
                NSLog("[narrowcast] dropped undecodable datagram (\(datagram.count) B)")
                continue
            }
            switch msg {
            case .authOK:
                await authWaiter?.fulfill(.success(()))
                authWaiter = nil

            case .authFail:
                NSLog("[narrowcast] auth rejected by relay")
                await authWaiter?.fulfill(.failure(ConnectError.authFailed))
                authWaiter = nil

            case .welcome(let v, let lo, let hi, let sr):
                let info = ServerInfo(protocolVersion: v, minHz: lo, maxHz: hi, sampleRate: sr)
                await welcomeWaiter?.fulfill(.success(info))
                welcomeWaiter = nil
                eventsContinuation?.yield(.welcome(info))

            case .audio(let opus, let seq):
                lossTracker.recordReceived(.audio)
                eventsContinuation?.yield(.audio(opus: opus, seq: seq))

            case .fft(let bins):
                lossTracker.recordReceived(.fft)
                eventsContinuation?.yield(.fft(bins: bins))

            case .status(let s, let q, let m, let f, let cc):
                lossTracker.recordReceived(.status)
                eventsContinuation?.yield(.status(smeter: s, squelch: q, mode: m, freq: f, clientCount: cc))

            case .seqMark(let a, let f, let s):
                if let sample = lossTracker.observeSeqMark(audioSent: a, fftSent: f, statusSent: s) {
                    eventsContinuation?.yield(.loss(sample))
                    // Echo the loss measurement back to the server so it can
                    // adapt FFT rate + Opus bitrate. Best-effort; failure to
                    // send is harmless — server falls back to full quality
                    // when no reports arrive.
                    let report = ClientMessage.qualityReport(
                        audioLossPct: sample.audioLossPct,
                        fftLossPct: sample.fftLossPct,
                        windowMs: sample.windowMs
                    )
                    try? await transport.send(report.encode())
                }

            case .pong(let token):
                // Tokens from other clients arrive here too (the relay fans
                // server datagrams out to everyone), so only ours count.
                if let sentAt = pings.removeValue(forKey: token) {
                    eventsContinuation?.yield(.rtt(CACurrentMediaTime() - sentAt))
                }

            case .unknown(let t):
                NSLog("[narrowcast] unknown datagram type 0x%02x", t)
                eventsContinuation?.yield(.unknown(typeByte: t))
            }
        }
        eventsContinuation?.yield(.disconnected)
        eventsContinuation?.finish()
        eventsContinuation = nil
    }
}

// OneShot is a single-fulfilment async waiter with a deadline. Used to bridge
// individual handshake replies into structured async/await control flow.
fileprivate actor OneShot<T: Sendable> {
    private var resolved: Result<T, Error>?
    private var continuation: CheckedContinuation<T, Error>?
    private let timeout: TimeInterval
    private let onTimeoutError: Error
    private var timeoutTask: Task<Void, Never>?

    init(timeout: TimeInterval, onTimeout: Error) {
        self.timeout = timeout
        self.onTimeoutError = onTimeout
    }

    var value: T {
        get async throws {
            if let resolved {
                switch resolved {
                case .success(let v): return v
                case .failure(let e): throw e
                }
            }
            return try await withCheckedThrowingContinuation { cc in
                self.continuation = cc
                self.timeoutTask = Task { [weak self] in
                    try? await Task.sleep(nanoseconds: UInt64((self?.timeout ?? 5) * 1_000_000_000))
                    await self?.fireTimeout()
                }
            }
        }
    }

    func fulfill(_ result: Result<T, Error>) {
        guard resolved == nil else { return }
        resolved = result
        timeoutTask?.cancel()
        timeoutTask = nil
        guard let cc = continuation else { return }
        continuation = nil
        switch result {
        case .success(let v): cc.resume(returning: v)
        case .failure(let e): cc.resume(throwing: e)
        }
    }

    private func fireTimeout() {
        guard resolved == nil else { return }
        resolved = .failure(onTimeoutError)
        guard let cc = continuation else { return }
        continuation = nil
        cc.resume(throwing: onTimeoutError)
    }
}
