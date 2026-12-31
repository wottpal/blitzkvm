import Foundation

/// A password prompt and what's typed into it. Both belong to the one device
/// that asked: at its address, with the certificate it showed.
struct Login {
    /// This prompt, unlike any before it: a draft typed for one isn't
    /// another's.
    private(set) var prompt = 0
    private(set) var address: String?
    private var certificate: String?
    private var typed: String?

    /// A device asks for the password.
    mutating func asked(at address: String, certificate: String?) {
        prompt += 1
        self.address = address
        self.certificate = certificate.flatMap { $0.isEmpty ? nil : $0 }
        typed = nil
    }

    /// False when it was typed for an earlier prompt, or the session is with
    /// another address by now: then nothing is kept, and that one has to ask
    /// itself.
    mutating func submit(_ password: String, for prompt: Int, to address: String) -> Bool {
        guard prompt == self.prompt else { return false }
        guard address == self.address else {
            end()
            return false
        }
        typed = password
        return true
    }

    /// The password on trial, for the device it was typed for.
    func password(for address: String) -> String? { address == self.address ? typed : nil }
    /// Whom the login may go to, though nothing is pinned yet.
    func certificate(for address: String) -> String? { address == self.address ? certificate : nil }

    /// The device took the password: it's kept from here on.
    mutating func accepted(at address: String) -> String? {
        defer { end() }
        return password(for: address)
    }

    /// Nobody is asked any more.
    mutating func end() { (address, certificate, typed) = (nil, nil, nil) }
}

/// The passwords' place: the keychain, or a test's.
struct PasswordStore {
    /// Nil when there is none; throws when that can't be told.
    var read: (String) throws -> String?
    var write: (String, String) -> Bool
    var delete: (String) -> Bool

    static let keychain = PasswordStore(read: { try Keychain.findPassword(account: $0) },
                                        write: { Keychain.setPassword($0, account: $1) },
                                        delete: { Keychain.deletePassword(account: $0) })
}
