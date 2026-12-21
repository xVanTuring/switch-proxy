import XCTest
import Network

/// End-to-end tests for the local relay. Every server here (target, upstream proxy)
/// is a listener on 127.0.0.1, so the tests never touch the real network.
final class ProxyRelayTests: XCTestCase {
    private var relay: ProxyRelay?
    private var listeners: [NWListener] = []
    private let serverQueue = DispatchQueue(label: "test.server")
    /// Server-side connections, retained so they stay open (touched on serverQueue only).
    private var serverConns: [NWConnection] = []

    override func tearDown() {
        relay?.onReady = nil
        relay?.stop()
        relay = nil
        listeners.forEach { $0.cancel() }
        listeners = []
        serverQueue.sync {
            serverConns.forEach { $0.cancel() }
            serverConns = []
        }
        super.tearDown()
    }

    // MARK: Failures get a reply instead of hanging

    /// Direct mode, target refuses the connection: NWConnection reports this as
    /// `.waiting` and would retry forever. The relay must answer 502 right away,
    /// long before the dial timeout.
    func testDirectConnectToRefusedPortReturns502Quickly() throws {
        let relayPort = try startRelay(upstream: nil, dialTimeout: 30)
        let target = try refusedPort()

        let start = Date()
        let client = TestClient(port: relayPort)
        client.send("CONNECT 127.0.0.1:\(target) HTTP/1.1\r\nHost: 127.0.0.1:\(target)\r\n\r\n")
        let reply = client.readHeader(timeout: 5)

        XCTAssertTrue(reply.hasPrefix("HTTP/1.1 502"), "got: \(reply.debugDescription)")
        XCTAssertLessThan(Date().timeIntervalSince(start), 5)
    }

    /// Direct mode, plain (non-CONNECT) HTTP to a refused port also gets a 502.
    func testDirectPlainHTTPToRefusedPortReturns502() throws {
        let relayPort = try startRelay(upstream: nil, dialTimeout: 30)
        let target = try refusedPort()

        let client = TestClient(port: relayPort)
        client.send("GET http://127.0.0.1:\(target)/ HTTP/1.1\r\nHost: 127.0.0.1:\(target)\r\n\r\n")
        let reply = client.readHeader(timeout: 5)

        XCTAssertTrue(reply.hasPrefix("HTTP/1.1 502"), "got: \(reply.debugDescription)")
    }

    /// SOCKS5 inbound, direct mode, refused target: SOCKS "general failure" reply.
    func testSocksInboundToRefusedPortReturnsFailure() throws {
        let relayPort = try startRelay(upstream: nil, dialTimeout: 30)
        let target = try refusedPort()

        let client = TestClient(port: relayPort)
        // Greeting (no auth) + CONNECT 127.0.0.1:target in one write.
        client.send(Data([0x05, 0x01, 0x00,
                          0x05, 0x01, 0x00, 0x01, 127, 0, 0, 1,
                          UInt8(target >> 8), UInt8(target & 0xFF)]))
        let reply = [UInt8](client.read(timeout: 5) { $0.count >= 12 })

        XCTAssertEqual(reply.count, 12, "got: \(reply)")
        guard reply.count >= 4 else { return }
        XCTAssertEqual(Array(reply[0..<2]), [0x05, 0x00], "method selection")
        XCTAssertEqual(reply[2], 0x05)
        XCTAssertEqual(reply[3], 0x01, "REP should be general failure")
    }

    /// HTTP upstream that refuses the connection: 502, not a silent hang.
    func testHTTPUpstreamRefusedReturns502() throws {
        let upstreamPort = try refusedPort()
        let relayPort = try startRelay(upstream: config(.http, upstreamPort), dialTimeout: 30)

        let client = TestClient(port: relayPort)
        client.send("CONNECT example.com:443 HTTP/1.1\r\nHost: example.com:443\r\n\r\n")
        let reply = client.readHeader(timeout: 5)

        XCTAssertTrue(reply.hasPrefix("HTTP/1.1 502"), "got: \(reply.debugDescription)")
    }

    /// Upstream accepts TCP but never answers the SOCKS5 handshake: the dial
    /// timeout must end the wait with a 502. (The target name is only sent to the
    /// local upstream, never resolved.)
    func testSilentSocksUpstreamTimesOutWith502() throws {
        let upstreamPort = try startServer { [weak self] conn in
            guard let self else { return }
            self.serverConns.append(conn)
            conn.start(queue: self.serverQueue) // accept, then say nothing
        }
        let relayPort = try startRelay(upstream: config(.socks5, upstreamPort), dialTimeout: 1)

        let start = Date()
        let client = TestClient(port: relayPort)
        client.send("CONNECT example.com:443 HTTP/1.1\r\nHost: example.com:443\r\n\r\n")
        let reply = client.readHeader(timeout: 5)
        let elapsed = Date().timeIntervalSince(start)

        XCTAssertTrue(reply.hasPrefix("HTTP/1.1 502"), "got: \(reply.debugDescription)")
        XCTAssertGreaterThanOrEqual(elapsed, 0.9, "should wait for the dial timeout")
        XCTAssertLessThan(elapsed, 5)
    }

    // MARK: Working paths still work

    /// Direct CONNECT to a reachable target: 200, then bytes flow both ways.
    func testDirectConnectTunnelsData() throws {
        let relayPort = try startRelay(upstream: nil)
        let target = try startEchoServer()

        let client = TestClient(port: relayPort)
        client.send("CONNECT 127.0.0.1:\(target) HTTP/1.1\r\nHost: 127.0.0.1:\(target)\r\n\r\n")
        let reply = client.readHeader(timeout: 5)
        XCTAssertTrue(reply.hasPrefix("HTTP/1.1 200"), "got: \(reply.debugDescription)")

        client.send("ping")
        let echoed = client.read(timeout: 5) { $0.count >= 4 }
        XCTAssertEqual(String(decoding: echoed, as: UTF8.self), "ping")
    }

    /// Direct plain HTTP: the absolute-form request is rewritten to origin-form with
    /// `Connection: close` before it reaches the target (the echo server sends it back).
    func testDirectPlainHTTPRewritesRequest() throws {
        let relayPort = try startRelay(upstream: nil)
        let target = try startEchoServer()

        let client = TestClient(port: relayPort)
        client.send("GET http://127.0.0.1:\(target)/a?b=1 HTTP/1.1\r\nHost: 127.0.0.1:\(target)\r\n"
                    + "Proxy-Connection: keep-alive\r\n\r\n")
        let forwarded = client.readHeader(timeout: 5)

        XCTAssertTrue(forwarded.hasPrefix("GET /a?b=1 HTTP/1.1\r\n"), "got: \(forwarded.debugDescription)")
        XCTAssertTrue(forwarded.contains("\r\nConnection: close\r\n"))
        XCTAssertFalse(forwarded.lowercased().contains("proxy-connection"))
    }

    // MARK: Switching upstream

    /// After a switch the relay drops open tunnels (so clients reconnect through
    /// the new route) and keeps accepting new connections.
    func testCloseAllSessionsDropsOpenTunnelsAndKeepsListening() throws {
        let relayPort = try startRelay(upstream: nil)
        let target = try startEchoServer()

        let client = TestClient(port: relayPort)
        client.send("CONNECT 127.0.0.1:\(target) HTTP/1.1\r\nHost: 127.0.0.1:\(target)\r\n\r\n")
        XCTAssertTrue(client.readHeader(timeout: 5).hasPrefix("HTTP/1.1 200"))
        client.send("ping")
        XCTAssertEqual(String(decoding: client.read(timeout: 5) { $0.count >= 4 }, as: UTF8.self), "ping")

        relay?.closeAllSessions()
        XCTAssertTrue(client.waitUntilClosed(timeout: 5), "open tunnel should be closed")

        let again = TestClient(port: relayPort)
        again.send("CONNECT 127.0.0.1:\(target) HTTP/1.1\r\nHost: 127.0.0.1:\(target)\r\n\r\n")
        XCTAssertTrue(again.readHeader(timeout: 5).hasPrefix("HTTP/1.1 200"), "relay still accepts")
    }

    // MARK: Outbound connection settings

    /// The relay is the system proxy, so its own outbound connections must ignore
    /// the system proxy; otherwise direct mode loops back into the relay. (The
    /// end-to-end tests can't catch this: they only dial 127.0.0.1, which the
    /// system proxy bypasses.)
    func testOutboundConnectionsIgnoreSystemProxy() {
        let params = ProxyRelay.outboundParameters()
        XCTAssertTrue(params.preferNoProxies)
        let tcp = params.defaultProtocolStack.transportProtocol as? NWProtocolTCP.Options
        XCTAssertEqual(tcp?.connectionTimeout, ProxyRelay.tcpConnectTimeout)
    }

    // MARK: Helpers

    private func config(_ kind: ProxyKind, _ port: UInt16) -> ProxyConfig {
        ProxyConfig(name: "test", kind: kind, host: "127.0.0.1", port: Int(port))
    }

    /// Start a relay on a system-assigned port and return that port.
    private func startRelay(upstream: ProxyConfig?, dialTimeout: TimeInterval = 20) throws -> UInt16 {
        let relay = ProxyRelay()
        relay.activeConfigProvider = { upstream }
        relay.dialTimeout = dialTimeout
        let ready = expectation(description: "relay ready")
        var bound: UInt16 = 0
        relay.onReady = { port in
            guard let port, bound == 0 else { return }
            bound = port
            ready.fulfill()
        }
        try relay.start(port: 0)
        self.relay = relay
        wait(for: [ready], timeout: 5)
        return bound
    }

    /// Start a TCP listener on 127.0.0.1 (system-assigned port) and return its port.
    private func startServer(_ onConnection: @escaping (NWConnection) -> Void) throws -> UInt16 {
        let params = NWParameters.tcp
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: params)
        listener.newConnectionHandler = onConnection
        let ready = expectation(description: "server ready")
        listener.stateUpdateHandler = { if case .ready = $0 { ready.fulfill() } }
        listener.start(queue: serverQueue)
        wait(for: [ready], timeout: 5)
        listeners.append(listener)
        return try XCTUnwrap(listener.port?.rawValue)
    }

    /// A server that sends back whatever it receives.
    private func startEchoServer() throws -> UInt16 {
        try startServer { [weak self] conn in
            guard let self else { return }
            self.serverConns.append(conn)
            conn.start(queue: self.serverQueue)
            func echo() {
                conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, isComplete, error in
                    if let data, !data.isEmpty {
                        conn.send(content: data, completion: .contentProcessed { _ in echo() })
                    } else if !isComplete && error == nil {
                        echo()
                    }
                }
            }
            echo()
        }
    }

    /// A localhost port with nothing listening on it (connecting is refused).
    private func refusedPort() throws -> UInt16 {
        let port = try startServer { $0.cancel() }
        let listener = listeners.removeLast()
        let gone = expectation(description: "listener closed")
        listener.stateUpdateHandler = { if case .cancelled = $0 { gone.fulfill() } }
        listener.cancel()
        wait(for: [gone], timeout: 5)
        return port
    }
}

/// Minimal blocking TCP client for the tests.
private final class TestClient {
    private let conn: NWConnection
    private let cond = NSCondition()
    private var buffer = Data()
    private var closed = false

    init(port: UInt16) {
        conn = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        conn.start(queue: DispatchQueue(label: "test.client"))
        receiveLoop()
    }

    deinit { conn.cancel() }

    func send(_ string: String) { send(Data(string.utf8)) }

    func send(_ data: Data) {
        conn.send(content: data, completion: .contentProcessed { _ in })
    }

    /// Wait until `done(buffer)` holds, the connection closes, or `timeout` passes;
    /// returns (and consumes) everything received so far.
    func read(timeout: TimeInterval, until done: (Data) -> Bool) -> Data {
        let deadline = Date().addingTimeInterval(timeout)
        cond.lock()
        defer { cond.unlock() }
        while !done(buffer) && !closed {
            if !cond.wait(until: deadline) { break }
        }
        let out = buffer
        buffer.removeAll()
        return out
    }

    /// Wait until the peer closes the connection; true if it did within `timeout`.
    func waitUntilClosed(timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        cond.lock()
        defer { cond.unlock() }
        while !closed {
            if !cond.wait(until: deadline) { break }
        }
        return closed
    }

    /// Read up to and including the first blank line (an HTTP response / request head).
    func readHeader(timeout: TimeInterval) -> String {
        let data = read(timeout: timeout) { $0.range(of: Data("\r\n\r\n".utf8)) != nil }
        return String(decoding: data, as: UTF8.self)
    }

    private func receiveLoop() {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, isComplete, error in
            guard let self else { return }
            let ended = isComplete || error != nil
            self.cond.lock()
            if let data { self.buffer.append(data) }
            if ended { self.closed = true }
            self.cond.broadcast()
            self.cond.unlock()
            if !ended { self.receiveLoop() }
        }
    }
}
