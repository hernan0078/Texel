import Foundation
import Network

/// Serves the WebAssembly PlayStation 2 core and one disc image to the web view that runs it.
///
/// WebKit only gives a page shared memory (which the core's threads need) when it is "cross-origin isolated",
/// and for a page inside an app that works from a local HTTP server, not from a custom URL scheme. The server
/// listens on this device only, on a random port, and answers only requests that carry this launch's token.
final class PS2WebServer {
    private let listener: NWListener
    private let disc: URL
    private let root: URL
    let token = UUID().uuidString
    let port: UInt16

    var pageURL: URL { URL(string: "http://127.0.0.1:\(port)/\(token)/index.html")! }

    init?(disc: URL) {
        guard let root = Bundle.main.url(forResource: "playjs", withExtension: nil) else { return nil }
        self.disc = disc
        self.root = root
        var made: (NWListener, UInt16)?
        for _ in 0..<20 where made == nil {
            let candidate = UInt16.random(in: 49152...65000)
            let parameters = NWParameters.tcp
            parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: candidate)!)
            parameters.allowLocalEndpointReuse = true
            if let listener = try? NWListener(using: parameters) { made = (listener, candidate) }
        }
        guard let made else { return nil }
        listener = made.0
        port = made.1
        listener.newConnectionHandler = { [weak self] connection in self?.serve(connection) }
        listener.start(queue: .global(qos: .userInitiated))
    }

    func stop() { listener.cancel() }

    private static let isolation = [
        "Cross-Origin-Opener-Policy": "same-origin",
        "Cross-Origin-Embedder-Policy": "require-corp",
        "Cross-Origin-Resource-Policy": "same-origin",
        "Cache-Control": "no-store",
    ]

    /// One GET per connection, which is all the page needs.
    private func serve(_ connection: NWConnection) {
        connection.start(queue: .global(qos: .userInitiated))
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, _, _ in
            guard let self, let data, let text = String(data: data, encoding: .utf8) else { return connection.cancel() }
            let lines = text.components(separatedBy: "\r\n")
            let target = lines.first?.split(separator: " ").dropFirst().first.map(String.init) ?? "/"
            let range = lines.first { $0.lowercased().hasPrefix("range:") }?.dropFirst(6).trimmingCharacters(in: .whitespaces)
            let (status, headers, body) = self.respond(path: target.components(separatedBy: "?")[0], range: range)
            let reason = status == 206 ? "Partial Content" : status == 200 ? "OK" : "Not Found"
            var head = "HTTP/1.1 \(status) \(reason)\r\nConnection: close\r\n"
            for (key, value) in headers { head += "\(key): \(value)\r\n" }
            if headers["Content-Length"] == nil { head += "Content-Length: \(body.count)\r\n" }
            head += "\r\n"
            connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in connection.cancel() })
        }
    }

    private func respond(path: String, range: String?) -> (Int, [String: String], Data) {
        let prefix = "/\(token)/"
        guard path.hasPrefix(prefix) else { return (404, Self.isolation, Data()) }
        let name = String(path.dropFirst(prefix.count))
        guard !name.contains(".."), !name.contains("/") else { return (404, Self.isolation, Data()) }
        let isDisc = name == "disc.iso"
        guard let handle = try? FileHandle(forReadingFrom: isDisc ? disc : root.appendingPathComponent(name)) else {
            return (404, Self.isolation, Data())
        }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        var headers = Self.isolation
        switch (name as NSString).pathExtension {
        case "html": headers["Content-Type"] = "text/html; charset=utf-8"
        case "js": headers["Content-Type"] = "text/javascript"
        case "wasm": headers["Content-Type"] = "application/wasm"
        default: headers["Content-Type"] = "application/octet-stream"
        }
        headers["Accept-Ranges"] = "bytes"
        if let range, range.hasPrefix("bytes="), size > 0 {
            let parts = range.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
            let start = min(UInt64(parts.first ?? "") ?? 0, size - 1)
            let end = min(parts.count > 1 ? (UInt64(parts[1]) ?? size - 1) : size - 1, size - 1)
            try? handle.seek(toOffset: start)
            let data = end >= start ? ((try? handle.read(upToCount: Int(end - start + 1))) ?? Data()) : Data()
            headers["Content-Range"] = "bytes \(start)-\(end)/\(size)"
            headers["Content-Length"] = "\(data.count)"
            return (206, headers, data)
        }
        if isDisc {
            // The disc is never sent whole; the page asks for its size, then for ranges.
            headers["Content-Length"] = "0"
            headers["X-Size"] = "\(size)"
            return (200, headers, Data())
        }
        try? handle.seek(toOffset: 0)
        return (200, headers, (try? handle.readToEnd()) ?? Data())
    }
}
