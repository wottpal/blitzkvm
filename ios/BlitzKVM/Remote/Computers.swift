import JetKVMCore
import Network
import Observation
import RemoteControlKit
import UIKit

/// What this iPhone keeps about a computer beside the shared Device.
struct ComputerPreferences: Codable, Equatable {
    /// The JetKVM's approval broker, learned while connected: its requests
    /// are this computer's.
    var brokerID: String?
    /// And the computer it guards, by its daemon's key.
    var targetID: String?
    /// The display's EDID before Fit to iPhone changed it, until it's back.
    var originalEDID: String?
    var lastPicture: Date?
}

/// The saved computers: devices.json as on the Mac, passwords in the
/// keychain, the last picture of each, and which ones answer right now.
@MainActor @Observable
final class Computers {
    enum Reach: Equatable { case checking, online, offline }

    private(set) var devices: [Device] = []
    private(set) var reach: [String: Reach] = [:]
    private(set) var pictures: [String: UIImage] = [:]
    private(set) var preferences: [String: ComputerPreferences] = [:]
    @ObservationIgnored private let store: DeviceStore
    @ObservationIgnored private let folder: URL
    @ObservationIgnored private let passwords: PasswordStore
    @ObservationIgnored private var misses: [String: Int] = [:]

    init(folder: URL = AppFolder.url, passwords: PasswordStore = .keychain) {
        self.folder = folder
        self.passwords = passwords
        store = DeviceStore(url: folder.appendingPathComponent("devices.json"))
        devices = Self.sorted(store.devices)
        let file = folder.appendingPathComponent("phone.json")
        if let data = try? Data(contentsOf: file) {
            do { preferences = try JSONDecoder().decode([String: ComputerPreferences].self, from: data) } catch {
                // Kept aside: a display's original size may be in it.
                try? FileManager.default.moveItem(at: file, to: file.appendingPathExtension("unreadable-\(Int(Date().timeIntervalSince1970))"))
            }
        }
        for d in devices { pictures[d.id] = UIImage(contentsOfFile: pictureURL(d.id).path) }
    }

    /// The last used first.
    private static func sorted(_ devices: [Device]) -> [Device] {
        devices.sorted { ($0.lastConnected ?? .distantPast, $1.name) > ($1.lastConnected ?? .distantPast, $0.name) }
    }

    func device(_ id: String) -> Device? { devices.first { $0.id == id } }
    /// The computer a request is about: the one whose JetKVM named this
    /// broker and this target when it was last connected. None if two did.
    func device(broker: String, target: String) -> Device? {
        let found = devices.filter { preferences[$0.id]?.brokerID == broker && preferences[$0.id]?.targetID == target }
        return found.count == 1 ? found[0] : nil
    }

    /// The entry for a JetKVM that's already saved, by its ID or an address.
    func existing(deviceID: String?, addresses: [String]) -> Device? {
        if let deviceID {
            let same = devices.filter { $0.deviceID == deviceID }
            if let d = same.first(where: { $0.keepsOwnPassword != true }) ?? same.first { return d }
        }
        let wanted = Set(addresses.map { $0.lowercased() })
        return devices.first { d in
            (d.deviceID == nil || deviceID == nil) && d.addresses.contains { wanted.contains($0.lowercased()) }
        }
    }

    /// Adds a computer, or an address to the one that's saved already. Not
    /// for one from a link (`trusted` false): that becomes an entry of its
    /// own. Nobody can vouch for an address before its JetKVM has logged us
    /// in, so a new one costs the stored password: it's asked for again.
    /// Nil when it couldn't be saved.
    func add(_ new: Device, trusted: Bool) -> Device? {
        guard trusted, var known = existing(deviceID: new.deviceID, addresses: new.addresses) else {
            return save(new) ? new : nil
        }
        let isNew = self.isNew(new.addresses, for: known.id)
        known.addresses = new.addresses + known.addresses.filter { a in !new.addresses.contains { $0.lowercased() == a.lowercased() } }
        known.certificateSHA256 = known.certificateSHA256 ?? new.certificateSHA256
        // Saved in one step with the address: from here on the password isn't
        // used. It's deleted last, so whatever fails on the way, it's neither
        // lost nor sent there.
        if isNew { known.asksPassword = true }
        guard save(known) else { return nil }
        if isNew { setPassword(nil, of: known) }
        if let id = new.deviceID { learned(deviceID: id, for: known.id) }
        known = self.device(known.id) ?? known
        return known
    }

    /// Whether one of these addresses isn't the saved computer's yet.
    func isNew(_ addresses: [String], for id: String) -> Bool {
        let had = Set((device(id)?.addresses ?? []).map { $0.lowercased() })
        return addresses.contains { !had.contains($0.lowercased()) }
    }

    /// Saves what was edited, with a password entered along with it (nil:
    /// none was). A new address costs the stored one, as in `add`: a typo may
    /// be another JetKVM. False when it couldn't be saved.
    func edit(_ edited: Device, password: String?, forgets: Bool) -> Bool {
        var edited = edited
        let isNew = self.isNew(edited.addresses, for: edited.id)
        if isNew { edited.asksPassword = true }
        guard save(edited) else { return false }
        if password != nil || forgets || isNew { setPassword(password, of: edited) }
        return true
    }

    /// The JetKVM's password as it was last accepted, if it may be used. As
    /// everywhere here, by the entry as it is saved, not as a session has it:
    /// where a password is kept changes with the ID (credentialAccount).
    func password(of device: Device) -> String? {
        guard let saved = self.device(device.id), saved.asksPassword != true else { return nil }
        return try? passwords.read(saved.credentialAccount)
    }

    /// Nil forgets it. False when that couldn't be done.
    @discardableResult
    func setPassword(_ password: String?, of device: Device) -> Bool {
        guard var saved = self.device(device.id),
              password.map({ passwords.write($0, saved.credentialAccount) }) ?? passwords.delete(saved.credentialAccount) else { return false }
        guard saved.asksPassword != nil else { return true }
        saved.asksPassword = nil
        return save(saved)
    }

    /// The JetKVM told its ID, which pins it from now on. When another entry
    /// has the same, this one keeps a password of its own. Its password is
    /// in the new place before the old one is given up; where that fails, it
    /// stays as it is, and the next connection tries again.
    func learned(deviceID: String, for id: String) {
        guard var device = device(id), device.deviceID == nil else { return }
        let before = device.credentialAccount
        guard let password = try? passwords.read(before).map(Optional.some) ?? .some(nil) else { return }
        if devices.contains(where: { $0.id != id && $0.deviceID == deviceID }) { device.keepsOwnPassword = true }
        device.deviceID = deviceID
        let after = device.credentialAccount
        if before != after, let password, !passwords.write(password, after) { return }
        guard save(device) else {
            if before != after, password != nil { _ = passwords.delete(after) }
            return
        }
        if before != after { _ = passwords.delete(before) }
    }

    /// False when it couldn't be written: then all stays as it was.
    @discardableResult
    func save(_ device: Device) -> Bool { commit { $0.upsert(device) } }

    @discardableResult
    func remove(_ device: Device) -> Bool {
        let account = (self.device(device.id) ?? device).credentialAccount
        guard commit({ $0.remove(id: device.id) }) else { return false }
        if !store.uses(credentialAccount: account) || account == device.id { _ = passwords.delete(account) }
        _ = passwords.delete(device.id)
        try? FileManager.default.removeItem(at: pictureURL(device.id))
        pictures[device.id] = nil
        preferences[device.id] = nil
        reach[device.id] = nil
        writePreferences(preferences)
        return true
    }

    private func commit(_ change: (DeviceStore) -> Void) -> Bool {
        do { try store.commit(change) } catch {
            AppLog.log("devices.json: \(error.localizedDescription)")
            return false
        }
        devices = Self.sorted(store.devices)
        return true
    }

    /// False when it couldn't be written: then nothing changed.
    @discardableResult
    func update(_ id: String, _ change: (inout ComputerPreferences) -> Void) -> Bool {
        var p = preferences[id] ?? ComputerPreferences()
        change(&p)
        guard p != preferences[id] else { return true }
        var all = preferences
        all[id] = p
        guard writePreferences(all) else { return false }
        preferences = all
        return true
    }

    @discardableResult
    private func writePreferences(_ preferences: [String: ComputerPreferences]) -> Bool {
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try JSONEncoder().encode(preferences).write(to: folder.appendingPathComponent("phone.json"), options: [.atomic, .completeFileProtectionUnlessOpen])
            return true
        } catch {
            AppLog.log("phone.json: \(error.localizedDescription)")
            return false
        }
    }

    // MARK: Pictures

    static var keepsPictures: Bool {
        get { UserDefaults.standard.object(forKey: "keepsPictures") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "keepsPictures") }
    }

    private func pictureURL(_ id: String) -> URL { folder.appendingPathComponent("picture-\(id).jpg") }

    func setPicture(_ image: UIImage, for id: String) {
        guard Self.keepsPictures, device(id) != nil else { return }
        pictures[id] = image
        update(id) { $0.lastPicture = Date() }
        // Only while the iPhone is unlocked, and in no backup.
        var url = pictureURL(id)
        try? image.jpegData(compressionQuality: 0.6)?.write(to: url, options: [.atomic, .completeFileProtection])
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try? url.setResourceValues(values)
    }

    func forgetPictures() {
        for d in devices { try? FileManager.default.removeItem(at: pictureURL(d.id)) }
        pictures = [:]
        for d in devices { update(d.id) { $0.lastPicture = nil } }
    }

    // MARK: Who answers

    /// While the list shows: every 10 s. Plain HTTP requests; a session
    /// would take over someone else's.
    func watch() async {
        while !Task.isCancelled {
            await check()
            try? await Task.sleep(for: .seconds(10))
        }
    }

    func check() async {
        await withTaskGroup(of: (String, Bool).self) { group in
            for d in devices {
                if reach[d.id] == nil { reach[d.id] = .checking }
                group.addTask {
                    let result = await AddressProbe.choose(addresses: d.addresses, expectedDeviceID: d.deviceID,
                                                           fetch: AddressProbe.httpFetch(certSHA256: d.certificateSHA256))
                    if case .success = result { return (d.id, true) }
                    return (d.id, false)
                }
            }
            for await (id, answers) in group where !Task.isCancelled {
                misses[id] = answers ? 0 : (misses[id] ?? 0) + 1
                // One miss is a hiccup, unless it never answered.
                if answers { reach[id] = .online } else if reach[id] != .online || misses[id]! >= 2 { reach[id] = .offline }
            }
        }
    }
}

/// JetKVMs that announce themselves in the local network (firmware 0.5.11
/// and later).
@MainActor @Observable
final class NearbyDevices {
    struct Found: Identifiable, Equatable {
        var id: String
        var name: String
        var address: String
        var deviceID: String?
    }

    private(set) var found: [Found] = []
    /// iOS doesn't let the app look (Local Network is off in Settings).
    private(set) var isDenied = false
    @ObservationIgnored private var browser: NWBrowser?

    func start() {
        guard browser == nil else { return }
        let browser = NWBrowser(for: .bonjourWithTXTRecord(type: "_jetkvm._tcp", domain: nil), using: .tcp)
        browser.stateUpdateHandler = { [weak self] state in
            MainActor.assumeIsolated {
                switch state {
                case .waiting(let error), .failed(let error):
                    // kDNSServiceErr_PolicyDenied
                    if case .dns(let code) = error, code == -65570 { self?.isDenied = true }
                case .ready: self?.isDenied = false
                default: break
                }
            }
        }
        browser.browseResultsChangedHandler = { [weak self] results, _ in
            MainActor.assumeIsolated {
                self?.found = results.compactMap(Self.device).sorted { $0.name < $1.name }
            }
        }
        browser.start(queue: .main)
        self.browser = browser
    }

    func stop() {
        browser?.cancel()
        browser = nil
    }

    private static func device(_ result: NWBrowser.Result) -> Found? {
        guard case .service(let name, _, _, _) = result.endpoint else { return nil }
        var id: String?
        if case .bonjour(let txt) = result.metadata { id = txt["id"] }
        // The service carries the JetKVM's host name, which it answers to.
        return Found(id: id ?? name, name: name, address: "\(name.lowercased()).local", deviceID: id)
    }
}
