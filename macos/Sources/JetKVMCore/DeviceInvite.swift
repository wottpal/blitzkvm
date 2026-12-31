import Foundation

/// A saved device as a link, for the iPhone app: the Mac shows it as a QR
/// code, so nobody has to type addresses. It holds how to reach the JetKVM
/// and how to recognize it, never its password.
public struct DeviceInvite: Codable, Hashable, Sendable {
    public static let scheme = "blitzkvm-device"
    /// A code that holds more isn't one of these.
    static let maxLength = 4096

    public var name: String
    public var addresses: [String]
    public var deviceID: String?
    public var certificateSHA256: String?
    /// ModifierProfile: the computer is a Mac or a PC.
    public var system: String

    private enum CodingKeys: String, CodingKey {
        case name = "n", addresses = "a", deviceID = "i", certificateSHA256 = "c", system = "s"
    }

    public init(_ device: Device) {
        name = device.name
        addresses = device.addresses.map(Self.withoutLogin)
        deviceID = device.deviceID
        certificateSHA256 = device.certificateSHA256
        system = device.modifierProfile
    }

    /// "http://user:password@host" without the login: the code says it holds
    /// no password.
    private static func withoutLogin(_ address: String) -> String {
        let start = address.range(of: "://")?.upperBound ?? address.startIndex
        let end = address[start...].firstIndex { "/?#".contains($0) } ?? address.endIndex
        guard let at = address[start..<end].lastIndex(of: "@") else { return address }
        return String(address[..<start] + address[address.index(after: at)...])
    }

    public init?(_ text: String) {
        let prefix = Self.scheme + ":"
        guard text.count <= Self.maxLength, text.lowercased().hasPrefix(prefix) else { return nil }
        var body = text.dropFirst(prefix.count).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        body += String(repeating: "=", count: (4 - body.count % 4) % 4)
        guard let data = Data(base64Encoded: body), let invite = try? JSONDecoder().decode(DeviceInvite.self, from: data) else { return nil }
        self = invite
        name = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(80))
        addresses = addresses.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty && $0.count <= 260 }
        guard !addresses.isEmpty, addresses.count <= 16 else { return nil }
    }

    public var link: String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = (try? encoder.encode(self)) ?? Data()
        return Self.scheme + ":" + data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
    }

    /// The device as the other app saves it.
    public var device: Device {
        var device = Device(name: name.isEmpty ? addresses[0] : name, addresses: addresses, deviceID: deviceID,
                            modifierProfile: ModifierProfile(rawValue: system) ?? .mac)
        device.certificateSHA256 = certificateSHA256
        return device
    }
}
