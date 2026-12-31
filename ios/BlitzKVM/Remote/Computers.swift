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
    /// The display's EDID before Fit to iPhone changed it, until it's back.
    var originalEDID: String?
    var lastPicture: Date?
    /// The keyboard when there is room for either.
    var usesSystemKeyboard: Bool?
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
    @ObservationIgnored private var misses: [String: Int] = [:]

    init(folder: URL = AppFolder.url) {
        self.folder = folder
        store = DeviceStore(url: folder.appendingPathComponent("devices.json"))
        devices = Self.sorted(store.devices)
        if let data = try? Data(contentsOf: folder.appendingPathComponent("phone.json")),
           let saved = try? JSONDecoder().decode([String: ComputerPreferences].self, from: data) { preferences = saved }
        for d in devices { pictures[d.id] = UIImage(contentsOfFile: pictureURL(d.id).path) }
    }

    /// The last used first.
    private static func sorted(_ devices: [Device]) -> [Device] {
        devices.sorted { ($0.lastConnected ?? .distantPast, $1.name) > ($1.lastConnected ?? .distantPast, $0.name) }
    }

    func device(_ id: String) -> Device? { devices.first { $0.id == id } }
    func device(broker: String) -> Device? { devices.first { preferences[$0.id]?.brokerID == broker } }

    /// The entry for a JetKVM that's already saved, by its ID or an address.
    func existing(deviceID: String?, addresses: [String]) -> Device? {
        if let deviceID, let d = devices.first(where: { $0.deviceID == deviceID }) { return d }
        let wanted = Set(addresses.map { $0.lowercased() })
        return devices.first { d in
            (d.deviceID == nil || deviceID == nil) && d.addresses.contains { wanted.contains($0.lowercased()) }
        }
    }

    /// Adds a computer, or updates the one that's saved already. Not for one
    /// from a link (`trusted` false): that always becomes an entry of its
    /// own, so a stranger's address never gets a saved computer's password.
    func add(_ new: Device, trusted: Bool) -> Device {
        guard trusted, var known = existing(deviceID: new.deviceID, addresses: new.addresses) else {
            save(new)
            return new
        }
        known.addresses = new.addresses + known.addresses.filter { a in !new.addresses.contains { $0.lowercased() == a.lowercased() } }
        known.certificateSHA256 = known.certificateSHA256 ?? new.certificateSHA256
        save(known)
        return known
    }

    /// Whether an entry may take the ID its JetKVM gave: the ID leads to the
    /// stored password, and whoever answers at an address can claim one.
    func mayAdopt(deviceID: String, for id: String) -> Bool {
        !devices.contains { $0.id != id && $0.deviceID == deviceID }
    }

    func save(_ device: Device) {
        store.upsert(device)
        write()
    }

    func remove(_ device: Device) {
        store.remove(id: device.id)
        if !store.uses(credentialAccount: device.credentialAccount) { Keychain.deletePassword(account: device.credentialAccount) }
        try? FileManager.default.removeItem(at: pictureURL(device.id))
        pictures[device.id] = nil
        preferences[device.id] = nil
        reach[device.id] = nil
        writePreferences()
        write()
    }

    private func write() {
        do { try store.save() } catch { AppLog.log("devices.json: \(error.localizedDescription)") }
        devices = Self.sorted(store.devices)
    }

    func update(_ id: String, _ change: (inout ComputerPreferences) -> Void) {
        var p = preferences[id] ?? ComputerPreferences()
        change(&p)
        guard p != preferences[id] else { return }
        preferences[id] = p
        writePreferences()
    }

    private func writePreferences() {
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(preferences) {
            try? data.write(to: folder.appendingPathComponent("phone.json"), options: [.atomic, .completeFileProtectionUnlessOpen])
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
