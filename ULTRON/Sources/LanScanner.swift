import Foundation

/// Yerel ağ yardımcıları: ULTRON bilgisayarını bulma ve 6 haneli kodla eşleştirme.
/// Not: İlk kullanımda iOS "yerel ağdaki cihazları bul" izni sorar; izin verilmezse tarama sonuçsuz kalır.
enum LanScanner {

    // MARK: - Özel (yerel) adres kontrolü

    static func isPrivate(_ ip: String) -> Bool {
        let p = ip.split(separator: ".").compactMap { Int($0) }
        guard p.count == 4 else { return false }
        if p[0] == 10 { return true }
        if p[0] == 192 && p[1] == 168 { return true }
        if p[0] == 172 && p[1] >= 16 && p[1] <= 31 { return true }
        return false
    }

    static func isAllowedHost(_ host: String) -> Bool {
        let h = host.lowercased()
        return h == "localhost" || h.hasSuffix(".local") || isPrivate(h) || h.hasPrefix("127.")
    }

    // MARK: - Telefonun bağlı olduğu /24 ağlar (ör. "192.168.1.")

    static func prefixes() -> [String] {
        var result: [String] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return result }
        defer { freeifaddrs(ifaddr) }

        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            let ifa = current.pointee
            cursor = ifa.ifa_next
            guard let addr = ifa.ifa_addr, addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            let flags = Int32(ifa.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0 else { continue }

            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let rc = getnameinfo(addr, socklen_t(addr.pointee.sa_len), &host, socklen_t(host.count),
                                 nil, 0, NI_NUMERICHOST)
            if rc == 0 {
                let ip = String(cString: host)
                if isPrivate(ip), let dot = ip.lastIndex(of: ".") {
                    let prefix = String(ip[...dot])
                    if !result.contains(prefix) { result.append(prefix) }
                }
            }
        }
        return result
    }

    // MARK: - Tarama (ULTRON sunucusunda http://IP:8765/mode {"public":..., "build":...} döner)

    static func scan(prefixes: [String],
                     port: Int,
                     onProgress: @escaping (Int, Int) -> Void,
                     onFound: @escaping ([String: Any]) -> Void) async {
        var hosts: [String] = []
        for prefix in prefixes {
            for i in 1...254 { hosts.append(prefix + String(i)) }
        }
        let total = hosts.count
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 0.9
        config.timeoutIntervalForResource = 1.5
        let session = URLSession(configuration: config)

        var done = 0
        var index = 0
        while index < hosts.count {
            let end = min(index + 48, hosts.count)
            let chunk = Array(hosts[index..<end])
            index = end
            await withTaskGroup(of: [String: Any]?.self) { group in
                for ip in chunk {
                    group.addTask {
                        return await probe(session: session, ip: ip, port: port)
                    }
                }
                for await found in group {
                    done += 1
                    if let found = found { onFound(found) }
                }
            }
            onProgress(done, total)
        }
    }

    private static func probe(session: URLSession, ip: String, port: Int) async -> [String: Any]? {
        guard let url = URL(string: "http://\(ip):\(port)/mode") else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 0.9
        request.cachePolicy = .reloadIgnoringLocalCacheData
        do {
            let (data, response) = try await session.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any],
                  obj["public"] != nil else { return nil }
            return [
                "type": "found",
                "host": ip,
                "port": port,
                "public": (obj["public"] as? Bool) ?? false,
                "build": (obj["build"] as? String) ?? ""
            ]
        } catch {
            return nil
        }
    }

    // MARK: - 6 haneli eşleştirme kodu → /apk/auth → oturum belirteci

    static func pair(host: String, port: Int, code: String) async -> [String: Any] {
        guard isAllowedHost(host), port >= 1, port <= 65535,
              let url = URL(string: "http://\(host):\(port)/apk/auth") else {
            return ["ok": false, "error": "Yalnızca yerel ağ adresleri desteklenir."]
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 5
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["code": code])
        do {
            let (data, response) = try await URLSession(configuration: .ephemeral).data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            let obj = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
            if status == 200, let session = obj["session"] as? String {
                return ["ok": true, "session": session]
            }
            return ["ok": false, "error": (obj["error"] as? String) ?? "Bağlanılamadı (\(status))"]
        } catch {
            return ["ok": false, "error": "Bilgisayara ulaşılamadı."]
        }
    }
}
