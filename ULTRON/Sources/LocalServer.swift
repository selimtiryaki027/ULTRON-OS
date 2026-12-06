import Foundation
import Network

/// Web arayüzünü uygulamanın içinden http://localhost:PORT adresinde sunar.
///
/// Neden yerel sunucu? WebKit'te mikrofon/kamera yalnızca güvenli bağlamlarda (https veya
/// localhost) çalışır; ayrıca http://localhost sayfasından yerel ağdaki ws://IP:8765
/// sunucusuna bağlanmak "karışık içerik" sayılmaz. Sunucu yalnızca bu cihazın içinden
/// erişilebilir (loopback) ve sadece uygulamanın kendi dosyalarını sunar.
final class LocalServer {
    private let root: URL
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "ultron.localserver")
    private(set) var port: UInt16 = 0

    init(root: URL) {
        self.root = root
    }

    /// Dinlemeye hazır olunca portu döner; başarısızsa nil.
    func start() -> UInt16? {
        listener?.cancel()
        listener = nil
        let candidates: [UInt16] = [38765, 38766, 38767, 0]
        // Önce yalnızca loopback; olmazsa (nadir) tüm arayüzlerde dene
        for loopbackOnly in [true, false] {
            for candidate in candidates {
                if let p = tryListen(on: candidate, loopbackOnly: loopbackOnly) {
                    port = p
                    return p
                }
            }
        }
        return nil
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    /// Sunucu hâlâ bağlantı kabul ediyor mu? (Uygulama arka plandan dönünce iOS dinleyiciyi
    /// sessizce kapatmış olabilir.) Sağlıklıysa sayfa yeniden yüklenmez, sohbet kaybolmaz.
    func checkHealth(completion: @escaping (Bool) -> Void) {
        guard port != 0, let nwPort = NWEndpoint.Port(rawValue: port) else {
            completion(false)
            return
        }
        let probe = NWConnection(host: "127.0.0.1", port: nwPort, using: .tcp)
        var finished = false
        let finish: (Bool) -> Void = { ok in
            if finished { return }
            finished = true
            probe.cancel()
            completion(ok)
        }
        probe.stateUpdateHandler = { state in
            switch state {
            case .ready: finish(true)
            case .failed, .waiting: finish(false)
            default: break
            }
        }
        probe.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 0.8) { finish(false) }
    }

    private func tryListen(on candidate: UInt16, loopbackOnly: Bool) -> UInt16? {
        let params = NWParameters.tcp
        if loopbackOnly { params.requiredInterfaceType = .loopback }
        let nwPort: NWEndpoint.Port = candidate == 0
            ? NWEndpoint.Port.any
            : (NWEndpoint.Port(rawValue: candidate) ?? NWEndpoint.Port.any)
        guard let l = try? NWListener(using: params, on: nwPort) else { return nil }

        let sem = DispatchSemaphore(value: 0)
        var started = false
        l.stateUpdateHandler = { state in
            switch state {
            case .ready:
                if !started {
                    started = true
                    sem.signal()
                }
            case .failed, .cancelled:
                if !started { sem.signal() }
            default:
                break
            }
        }
        l.newConnectionHandler = { [weak self] conn in
            self?.handle(conn)
        }
        l.start(queue: queue)
        _ = sem.wait(timeout: .now() + 2.0)

        if started, let p = l.port?.rawValue {
            listener = l
            return p
        }
        l.cancel()
        return nil
    }

    // MARK: - İstek işleme

    private func handle(_ conn: NWConnection) {
        conn.start(queue: queue)
        conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { [weak self] data, _, _, error in
            guard let self = self, error == nil, let data = data,
                  let text = String(data: data, encoding: .utf8) else {
                conn.cancel()
                return
            }
            let firstLine = text.components(separatedBy: "\r\n").first ?? ""
            let parts = firstLine.split(separator: " ")
            guard parts.count >= 2, parts[0] == "GET" else {
                self.respond(conn, status: 405, body: Data(), mime: "text/plain")
                return
            }
            var path = String(parts[1])
            if let q = path.firstIndex(of: "?") { path = String(path[..<q]) }
            path = path.removingPercentEncoding ?? path
            if path == "/" || path.isEmpty { path = "/index.html" }
            if path.contains("..") {
                self.respond(conn, status: 404, body: Data(), mime: "text/plain")
                return
            }
            let file = self.root.appendingPathComponent(String(path.dropFirst()))
            if let body = try? Data(contentsOf: file) {
                self.respond(conn, status: 200, body: body, mime: LocalServer.mime(for: file.pathExtension))
            } else {
                self.respond(conn, status: 404, body: Data(), mime: "text/plain")
            }
        }
    }

    private func respond(_ conn: NWConnection, status: Int, body: Data, mime: String) {
        let reason: String
        switch status {
        case 200: reason = "OK"
        case 404: reason = "Not Found"
        case 405: reason = "Method Not Allowed"
        default: reason = "Error"
        }
        let head = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: \(mime)\r\nContent-Length: \(body.count)\r\nCache-Control: no-cache\r\nConnection: close\r\n\r\n"
        var out = Data(head.utf8)
        out.append(body)
        conn.send(content: out, completion: .contentProcessed { _ in
            conn.cancel()
        })
    }

    private static func mime(for ext: String) -> String {
        switch ext.lowercased() {
        case "html": return "text/html; charset=utf-8"
        case "js": return "application/javascript; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "txt": return "text/plain; charset=utf-8"
        case "json": return "application/json; charset=utf-8"
        case "png": return "image/png"
        case "svg": return "image/svg+xml"
        default: return "application/octet-stream"
        }
    }
}
