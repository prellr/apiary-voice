// A live subscription to the host's event bus (GET /api/events, SSE).
// Routines that deliver to `companion` arrive here and get spoken; the
// HUD shows them. Reconnects with backoff; re-discovers the host each
// attempt (the desktop's port/token change per launch).

import Foundation

@MainActor
final class EventStream {
    var onEvent: (([String: Any]) -> Void)?
    private var task: Task<Void, Never>?
    private(set) var connected = false
    var onStatus: ((Bool) -> Void)?

    func start() {
        stop()
        task = Task { [weak self] in
            var backoff: UInt64 = 2
            while !Task.isCancelled {
                guard let host = ApiaryClient.discover() else {
                    await MainActor.run { self?.setConnected(false) }
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                    continue
                }
                var req = URLRequest(url: host.url.appendingPathComponent("/api/events"))
                if let t = host.token { req.setValue(t, forHTTPHeaderField: "x-apiary-token") }
                req.setValue("text/event-stream", forHTTPHeaderField: "accept")
                req.timeoutInterval = 3600
                do {
                    let (bytes, resp) = try await URLSession.shared.bytes(for: req)
                    guard let http = resp as? HTTPURLResponse, http.statusCode == 200 else {
                        throw URLError(.badServerResponse)
                    }
                    await MainActor.run { self?.setConnected(true) }
                    backoff = 2
                    for try await line in bytes.lines {
                        if Task.isCancelled { break }
                        guard line.hasPrefix("data:") else { continue }
                        let payload = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                        guard let d = payload.data(using: .utf8),
                              let ev = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { continue }
                        await MainActor.run { self?.onEvent?(ev) }
                    }
                } catch {
                    Log.write("events: disconnected: \(error.localizedDescription)")
                }
                await MainActor.run { self?.setConnected(false) }
                try? await Task.sleep(nanoseconds: backoff * 1_000_000_000)
                backoff = min(backoff * 2, 30)
            }
        }
    }

    func stop() {
        task?.cancel(); task = nil
        setConnected(false)
    }

    private func setConnected(_ c: Bool) {
        if connected != c { connected = c; onStatus?(c) }
    }
}
