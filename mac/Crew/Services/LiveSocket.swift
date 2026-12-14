import Foundation

enum ConnectionState: Equatable {
    case disconnected
    case connecting
    case connected
    case failed(String)

    var label: String {
        switch self {
        case .disconnected: return "Not connected"
        case .connecting: return "Connecting…"
        case .connected: return "Connected"
        case .failed(let why): return why
        }
    }
}

/// WebSocket to the engine with automatic reconnect (exponential backoff) and keepalive pings.
@MainActor
final class LiveSocket {
    var onEvent: (ServerEvent) -> Void = { _ in }
    var onOpen: () -> Void = {}
    var onState: (ConnectionState) -> Void = { _ in }

    private var task: URLSessionWebSocketTask?
    private let session = URLSession(configuration: .default)
    private var generation = 0
    private var attempt = 0
    private var reconnectTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?
    private var target: (URL, String)?

    func connect(baseURL: URL, token: String) {
        target = (baseURL, token)
        attempt = 0
        open()
    }

    func disconnect() {
        target = nil
        generation += 1
        reconnectTask?.cancel()
        pingTask?.cancel()
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        onState(.disconnected)
    }

    private func open() {
        guard let (base, token) = target else { return }
        generation += 1
        let gen = generation
        task?.cancel(with: .goingAway, reason: nil)
        var comps = URLComponents(url: base, resolvingAgainstBaseURL: false)!
        comps.scheme = base.scheme == "https" ? "wss" : "ws"
        comps.path = (comps.path.hasSuffix("/") ? String(comps.path.dropLast()) : comps.path) + "/ws"
        var req = URLRequest(url: comps.url!)
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let t = session.webSocketTask(with: req)
        task = t
        onState(.connecting)
        t.resume()
        receive(t, gen: gen)
    }

    private func receive(_ t: URLSessionWebSocketTask, gen: Int) {
        Task { @MainActor in
            var opened = false
            while gen == self.generation {
                do {
                    let msg = try await t.receive()
                    if !opened {
                        opened = true
                        self.attempt = 0
                        self.onState(.connected)
                        self.onOpen()
                        self.startPings(t, gen: gen)
                    }
                    let data: Data
                    switch msg {
                    case .string(let s): data = Data(s.utf8)
                    case .data(let d): data = d
                    @unknown default: continue
                    }
                    if let ev = try? JSONDecoder().decode(ServerEvent.self, from: data) { self.onEvent(ev) }
                } catch {
                    guard gen == self.generation else { return }
                    let status = (t.response as? HTTPURLResponse)?.statusCode
                    self.onState(.failed(status == 401 ? "Wrong token (401). Check Settings › Server." : "Can't reach the engine. Retrying…"))
                    self.scheduleReconnect()
                    return
                }
            }
        }
    }

    private func startPings(_ t: URLSessionWebSocketTask, gen: Int) {
        pingTask?.cancel()
        pingTask = Task { @MainActor in
            while !Task.isCancelled && gen == self.generation {
                try? await Task.sleep(for: .seconds(30))
                guard gen == self.generation else { return }
                try? await t.send(.string("{\"type\":\"ping\"}"))
            }
        }
    }

    private func scheduleReconnect() {
        pingTask?.cancel()
        reconnectTask?.cancel()
        attempt += 1
        let delay = min(pow(2.0, Double(attempt - 1)), 30)
        reconnectTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, self.target != nil else { return }
            self.open()
        }
    }
}
