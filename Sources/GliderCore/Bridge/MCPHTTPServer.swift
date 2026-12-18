import Darwin
import Foundation

/// Strict loopback-only (127.0.0.1) HTTP MCP server requiring Bearer auth via GLIDER_MCP_TOKEN.
public enum MCPHTTPServer {
    public static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let ab = Array(a.utf8)
        let bb = Array(b.utf8)
        guard ab.count == bb.count, !ab.isEmpty else { return false }
        var diff: UInt8 = 0
        for i in 0..<ab.count { diff |= ab[i] ^ bb[i] }
        return diff == 0
    }

    public static func parseBindSpec(_ spec: String) -> (host: String, port: UInt16)? {
        let parts = spec.split(separator: ":", maxSplits: 1)
        guard parts.count == 2,
              let port = UInt16(parts[1]),
              port >= 1024 else {
            return nil
        }
        let host = String(parts[0]).trimmingCharacters(in: .whitespaces)
        guard host == "127.0.0.1" else { return nil }
        return (host, port)
    }

    public static func runBlocking(bindSpec: String = "127.0.0.1:8766", socketPath: String = IPCPaths.defaultSocketPath()) -> Int32 {
        guard let target = parseBindSpec(bindSpec) else {
            fputs("Error: --mcp-http must bind to literal 127.0.0.1:<port>=1024..65535 (got '\(bindSpec)').\n", stderr)
            return 2
        }
        let token = (ProcessInfo.processInfo.environment["GLIDER_MCP_TOKEN"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard token.count >= 16 else {
            fputs("Error: GLIDER_MCP_TOKEN (at least 16 chars) is required for --mcp-http Bearer authentication.\n", stderr)
            return 2
        }

        let listenFD = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard listenFD >= 0 else {
            fputs("Error: failed to create HTTP socket.\n", stderr)
            return 1
        }
        var one: Int32 = 1
        _ = setsockopt(listenFD, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = target.port.bigEndian
        _ = inet_pton(AF_INET, target.host, &addr.sin_addr)

        let bindRC = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(listenFD, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRC == 0, Darwin.listen(listenFD, 32) == 0 else {
            Darwin.close(listenFD)
            fputs("Error: failed to bind \(target.host):\(target.port).\n", stderr)
            return 1
        }

        fputs("Glider MCP HTTP listening on http://\(target.host):\(target.port)/mcp (Bearer auth required)\n", stderr)
        fflush(stderr)

        DispatchQueue.global(qos: .userInitiated).async {
            while true {
                let clientFD = Darwin.accept(listenFD, nil, nil)
                if clientFD < 0 { continue }
                DispatchQueue.global(qos: .userInitiated).async {
                    handleConnection(fd: clientFD, expectedToken: token, socketPath: socketPath)
                }
            }
        }
        RunLoop.main.run()
        return 0
    }

    private static func handleConnection(fd: Int32, expectedToken: String, socketPath: String) {
        defer { Darwin.close(fd) }
        var tv = timeval(tv_sec: 10, tv_usec: 0)
        _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

        var raw = Data()
        var buf = [UInt8](repeating: 0, count: 8192)
        var headerEnd: Data.Index?
        var contentLength = 0

        while raw.count < 2 * 1024 * 1024 {
            let n = Darwin.read(fd, &buf, buf.count)
            if n <= 0 { break }
            raw.append(buf, count: n)
            if headerEnd == nil, let range = raw.range(of: Data("\r\n\r\n".utf8)) {
                headerEnd = range.upperBound
                let headerStr = String(decoding: raw[..<range.lowerBound], as: UTF8.self)
                for line in headerStr.split(separator: "\r\n") {
                    if line.lowercased().hasPrefix("content-length:") {
                        contentLength = Int(line.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)) ?? 0
                    }
                }
            }
            if let end = headerEnd, (raw.count - end) >= contentLength {
                break
            }
        }

        guard let bodyStart = headerEnd else {
            writeHTTP(fd: fd, status: "400 Bad Request", body: Data("{\"error\":\"malformed request\"}".utf8))
            return
        }
        let headerStr = String(decoding: raw[..<bodyStart], as: UTF8.self)
        let lines = headerStr.split(separator: "\r\n")
        guard let reqLine = lines.first else {
            writeHTTP(fd: fd, status: "400 Bad Request", body: Data())
            return
        }
        let parts = reqLine.split(separator: " ")
        let method = parts.count > 0 ? String(parts[0]) : ""
        let path = parts.count > 1 ? String(parts[1]) : ""

        var authHeader = ""
        for line in lines.dropFirst() {
            if line.lowercased().hasPrefix("authorization:") {
                authHeader = String(line.dropFirst("authorization:".count)).trimmingCharacters(in: .whitespaces)
            }
        }

        guard authHeader.hasPrefix("Bearer "),
              constantTimeEqual(String(authHeader.dropFirst("Bearer ".count)), expectedToken) else {
            writeHTTP(fd: fd, status: "401 Unauthorized", body: Data("{\"error\":\"unauthorized\"}".utf8))
            return
        }

        if method == "GET" && path == "/health" {
            let gui = IPCClient.isServerAlive(socketPath: socketPath)
            writeHTTP(fd: fd, status: "200 OK", body: Data("{\"ok\":true,\"gui_ipc\":\(gui ? "true" : "false")}".utf8))
            return
        }

        guard method == "POST" && (path == "/mcp" || path == "/") else {
            writeHTTP(fd: fd, status: "404 Not Found", body: Data("{\"error\":\"not found\"}".utf8))
            return
        }

        let body = Data(raw[bodyStart..<min(raw.count, bodyStart + contentLength)])
        let reply = MCPServer.dispatchOverTransport(reqData: body, socketPath: socketPath) ?? Data("{}".utf8)
        writeHTTP(fd: fd, status: "200 OK", body: reply)
    }

    private static func writeHTTP(fd: Int32, status: String, body: Data) {
        let header = "HTTP/1.1 \(status)\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        var payload = Data(header.utf8)
        payload.append(body)
        payload.withUnsafeBytes { ptr in
            guard let base = ptr.baseAddress else { return }
            var sent = 0
            while sent < payload.count {
                let n = Darwin.write(fd, base.advanced(by: sent), payload.count - sent)
                if n <= 0 { break }
                sent += n
            }
        }
    }
}
