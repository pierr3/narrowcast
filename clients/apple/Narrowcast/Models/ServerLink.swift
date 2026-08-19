import Foundation

// A server as a shareable link: `narrowcast://server?v=1&n=…&h=…&p=…`.
//
// The same string backs the QR code and the URL scheme, so a code held up to
// a camera and a link tapped in a message take identical paths through the
// app. It is a format that leaves the device and can come back months later
// into a different build, which is why it carries a version and why parsing
// refuses anything it cannot read in full rather than adding half a server.
//
// The password rides along when there is one to share. That is a deliberate
// choice and a real exposure — the code on screen IS the credential, and a
// photograph of it is enough to connect. The share screen says so. Nothing
// writes the code to disk or offers it as copyable text, which keeps it to a
// screen someone has to be looking at rather than a clipboard or a message
// history.
//
// No identifier travels. The scanning device mints its own, so two phones
// holding the same server don't collide on the Keychain key its password
// is filed under.
enum ServerLink {
    static let scheme = "narrowcast"
    static let host = "server"
    static let version = 1

    struct Payload: Equatable {
        var name: String
        var host: String
        var port: UInt16
        var requiresPassword: Bool
        var allowSelfSigned: Bool
        var password: String?

        init(server: Server, password: String?) {
            self.init(name: server.name, host: server.host, port: server.port,
                      requiresPassword: server.requiresPassword,
                      allowSelfSigned: server.allowSelfSigned, password: password)
        }

        init(name: String, host: String, port: UInt16, requiresPassword: Bool,
             allowSelfSigned: Bool, password: String?) {
            self.name = name
            self.host = host
            self.port = port
            self.requiresPassword = requiresPassword
            self.allowSelfSigned = allowSelfSigned
            self.password = password
        }

        /// A saved server for this payload, under a fresh identity.
        func makeServer() -> Server {
            Server(name: name, host: host, port: port,
                   requiresPassword: requiresPassword, allowSelfSigned: allowSelfSigned)
        }
    }

    enum ParseError: Error, Equatable {
        case notAServerLink
        case unsupportedVersion(Int)
        case missingHost
        case badPort(String)
    }

    static func url(for payload: Payload) -> URL {
        var fields: [(String, String)] = [
            ("v", String(version)),
            ("n", payload.name),
            ("h", payload.host),
            ("p", String(payload.port)),
            ("rq", payload.requiresPassword ? "1" : "0"),
            ("ss", payload.allowSelfSigned ? "1" : "0"),
        ]
        if let pw = payload.password, !pw.isEmpty {
            fields.append(("pw", pw))
        }
        let query = fields.map { "\($0.0)=\(encode($0.1))" }.joined(separator: "&")
        // Force-unwrap is safe: every value above is percent-encoded down to
        // the unreserved set, so the string is a valid URL by construction.
        return URL(string: "\(scheme)://\(host)?\(query)")!
    }

    static func parse(_ url: URL) throws -> Payload {
        guard url.scheme?.lowercased() == scheme,
              url.host?.lowercased() == host,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        else { throw ParseError.notAServerLink }

        // First occurrence wins, so a link with a field repeated cannot have
        // its meaning changed by an extra copy appended to the end.
        var fields: [String: String] = [:]
        for item in components.queryItems ?? [] where fields[item.name] == nil {
            fields[item.name] = item.value ?? ""
        }

        // A missing version is read as 1: links are short enough to be typed
        // by hand, and the first format is the only one that has existed.
        if let raw = fields["v"], let v = Int(raw), v != version {
            throw ParseError.unsupportedVersion(v)
        }

        guard let serverHost = fields["h"], !serverHost.isEmpty else {
            throw ParseError.missingHost
        }

        var port: UInt16 = 443
        if let raw = fields["p"], !raw.isEmpty {
            guard let parsed = UInt16(raw), parsed > 0 else { throw ParseError.badPort(raw) }
            port = parsed
        }

        let password = fields["pw"].flatMap { $0.isEmpty ? nil : $0 }

        return Payload(
            // A hand-typed link may carry no name; the host is a better label
            // than an empty row in the list.
            name: fields["n"].flatMap { $0.isEmpty ? nil : $0 } ?? serverHost,
            host: serverHost,
            port: port,
            // Both flags default to what the Add Server form defaults to.
            requiresPassword: fields["rq"].map { $0 == "1" } ?? true,
            allowSelfSigned: fields["ss"].map { $0 == "1" } ?? false,
            password: password
        )
    }

    /// Percent-encode down to the unreserved set. URLComponents would leave
    /// `+` alone, and a `+` in a query is read as a space by enough other
    /// software that a password containing one would arrive silently wrong.
    private static func encode(_ value: String) -> String {
        var unreserved = CharacterSet.alphanumerics
        unreserved.insert(charactersIn: "-._~")
        return value.addingPercentEncoding(withAllowedCharacters: unreserved) ?? ""
    }
}
