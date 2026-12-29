import CryptoKit
import Darwin
import Foundation

/// How the bridge reaches a JetKVM. A token goes only to an address that is
/// sure to be the JetKVM's:
/// - through Tailscale, which encrypts and knows its peers;
/// - over https with the certificate the app pinned;
/// - over plain http in the local network, only after the JetKVM has proved
///   that it knows the token (firmware D24): on another network, that
///   address is someone else's.
public struct AgentRoute: Equatable, Sendable {
    public enum Kind: String, Sendable, Comparable {
        case tailnet = "Tailscale", https, lan = "local network"

        /// Preferred first. Tailscale goes straight over the local network
        /// when both are there, so it costs next to nothing at home.
        private var rank: Int { self == .tailnet ? 0 : self == .https ? 1 : 2 }
        public static func < (a: Kind, b: Kind) -> Bool { a.rank < b.rank }
    }

    public var kind: Kind
    /// The JetKVM's web server: scheme, host and port.
    public var base: URL
    /// The certificate pin of an https address.
    public var pin: String?

    public init(kind: Kind, base: URL, pin: String? = nil) {
        self.kind = kind
        self.base = base
        self.pin = pin
    }

    /// 100.64.0.0/10 or fd7a:115c:a1e0::/48.
    static func isTailnet(_ address: String) -> Bool {
        var v4 = in_addr()
        if inet_pton(AF_INET, address, &v4) == 1 {
            let host = UInt32(bigEndian: v4.s_addr)
            return host >> 22 == 0x6440_0000 >> 22
        }
        var v6 = in6_addr()
        if inet_pton(AF_INET6, address, &v6) == 1 {
            return withUnsafeBytes(of: &v6) { Array($0.prefix(6)) == [0xFD, 0x7A, 0x11, 0x5C, 0xA1, 0xE0] }
        }
        return false
    }

    /// Whether Tailscale is on, by the addresses of this Mac's tunnels. Other
    /// VPNs use 100.64.0.0/10 too; the IPv6 range is Tailscale's own.
    static func tailscaleIsOn(_ tunnelAddresses: [String]) -> Bool {
        tunnelAddresses.contains { $0.contains(":") && isTailnet($0) }
    }

    /// This Mac's addresses on tunnel interfaces, and what a name resolves
    /// to: replaced in tests.
    public struct Network: Sendable {
        public var tunnelAddresses: @Sendable () -> [String]
        public var resolve: @Sendable (String) -> [String]

        public init(tunnelAddresses: @escaping @Sendable () -> [String], resolve: @escaping @Sendable (String) -> [String]) {
            self.tunnelAddresses = tunnelAddresses
            self.resolve = resolve
        }

        public static let system = Network(tunnelAddresses: {
            var list: UnsafeMutablePointer<ifaddrs>?
            guard getifaddrs(&list) == 0 else { return [] }
            defer { freeifaddrs(list) }
            return sequence(first: list, next: { $0?.pointee.ifa_next }).compactMap { entry -> String? in
                guard let entry, let address = entry.pointee.ifa_addr, String(cString: entry.pointee.ifa_name).hasPrefix("utun") else { return nil }
                return numeric(address, length: socklen_t(address.pointee.sa_len))
            }
        }, resolve: { host in
            var hints = addrinfo()
            hints.ai_socktype = SOCK_STREAM
            var list: UnsafeMutablePointer<addrinfo>?
            guard getaddrinfo(host, nil, &hints, &list) == 0 else { return [] }
            defer { freeaddrinfo(list) }
            return sequence(first: list, next: { $0?.pointee.ai_next }).compactMap { entry in
                guard let entry, let address = entry.pointee.ai_addr else { return nil }
                return numeric(address, length: entry.pointee.ai_addrlen)
            }
        })

        private static func numeric(_ address: UnsafePointer<sockaddr>, length: socklen_t) -> String? {
            guard [AF_INET, AF_INET6].contains(Int32(address.pointee.sa_family)) else { return nil }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(address, length, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { return nil }
            return String(cString: host)
        }
    }

    /// The routes a device's addresses give now, preferred first. A tailnet
    /// name becomes the address it resolves to, so that nothing between
    /// this check and the request can point it elsewhere. While Tailscale is
    /// off, a tailnet address is like any other: only with proof.
    public static func routes(for device: Device, network: Network = .system) -> [AgentRoute] {
        var routes: [AgentRoute] = []
        for address in device.addresses {
            let text = address.contains("://") ? address : "http://" + address
            guard var parts = URLComponents(string: text), let host = parts.host, !host.isEmpty else { continue }
            (parts.path, parts.query, parts.fragment, parts.user, parts.password) = ("", nil, nil, nil, nil)
            if parts.scheme?.lowercased() == "https" {
                // First use is the app's to decide.
                if let url = parts.url, let pin = device.certificateSHA256, !pin.isEmpty { routes.append(AgentRoute(kind: .https, base: url, pin: pin)) }
                continue
            }
            guard parts.scheme?.lowercased() == "http" else { continue }
            let bare = host.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
            if bare.lowercased().hasSuffix(".ts.net") || isTailnet(bare) {
                guard tailscaleIsOn(network.tunnelAddresses()) else {
                    if let url = parts.url { routes.append(AgentRoute(kind: .lan, base: url)) }
                    continue
                }
                // One address is enough: the peer is the same.
                guard let ip = (isTailnet(bare) ? [bare] : network.resolve(bare).filter(isTailnet)).first else { continue }
                parts.host = ip.contains(":") ? "[\(ip)]" : ip
                if let url = parts.url { routes.append(AgentRoute(kind: .tailnet, base: url)) }
            } else if let url = parts.url {
                routes.append(AgentRoute(kind: .lan, base: url))
            }
        }
        // Stable: the user's order within a kind.
        return routes.enumerated().sorted { ($0.element.kind, $0.offset) < ($1.element.kind, $1.offset) }.map(\.element)
    }

    // MARK: Proof (firmware D24)

    static func proof(token: String, id: String, nonce: Data) -> String {
        let key = SymmetricKey(data: SHA256.hash(data: Data(token.utf8)))
        let message = Data("jetkvm-token-proof-v1\n\(id)\n".utf8) + nonce
        return HMAC<SHA256>.authenticationCode(for: message, using: key).map { String(format: "%02x", $0) }.joined()
    }
}
