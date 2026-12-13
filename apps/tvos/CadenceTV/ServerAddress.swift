import Foundation

/// Turns what a person typed ("music.example.com", "192.168.1.20:8787") into a server URL.
enum ServerAddress {
    /// Hosts where plain http is expected: private and loopback IPs, `.local`-style names,
    /// and single-label names like `nas`.
    static func isLocalHost(_ host: String) -> Bool {
        let h = host.lowercased()
        if h == "localhost" || !h.contains(".") && !h.contains(":") { return true }
        if h.hasSuffix(".local") || h.hasSuffix(".lan") || h.hasSuffix(".home.arpa") { return true }
        let parts = h.split(separator: ".").compactMap { Int($0) }
        guard parts.count == 4, parts.allSatisfy({ (0...255).contains($0) }) else { return h == "::1" }
        switch (parts[0], parts[1]) {
        case (10, _), (127, _), (192, 168), (169, 254): return true
        case (172, 16...31): return true
        case (100, 64...127): return true // Tailscale
        default: return false
        }
    }

    /// The server's base URL (no path), or nil when the input can't be one.
    static func baseURL(from input: String) -> URL? {
        var text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains(" ") else { return nil }
        if !text.contains("://") {
            let host = text.split(separator: "/").first.map(String.init) ?? text
            let bare = host.split(separator: ":").count > 2 ? host : String(host.split(separator: ":").first ?? "")
            text = (isLocalHost(bare) ? "http://" : "https://") + text
        }
        guard var parts = URLComponents(string: text),
              let scheme = parts.scheme?.lowercased(), scheme == "http" || scheme == "https",
              let host = parts.host, !host.isEmpty,
              parts.user == nil, parts.password == nil
        else { return nil }
        // Plain http over the internet is refused: it would send passwords in the clear.
        if scheme == "http" && !isLocalHost(host) { return nil }
        parts.path = ""
        parts.query = nil
        parts.fragment = nil
        return parts.url
    }
}
