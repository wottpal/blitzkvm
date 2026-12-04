import Foundation

/// What the Devices window knows about each device's reachability, and when
/// it probes next. One missed probe is not "offline": Wi-Fi power save, a
/// network still coming up after wake or a busy JetKVM each lose one.
public struct DeviceReachability<ID: Hashable> {
    /// One probe's result.
    public enum Answer: Equatable {
        case online(address: String)
        /// Another JetKVM answers at the device's address.
        case otherDevice
        case none
    }

    public enum State: Equatable {
        /// No answer yet, or an offline device is being checked anew.
        case checking
        case online(address: String)
        case offline
        case otherDevice
    }

    public struct Tuning {
        /// Between rounds while every device answers.
        public var interval: TimeInterval = 30
        /// Between rounds while a device doesn't: it shows as soon as it is back.
        public var offlineInterval: TimeInterval = 5
        /// After a first missed probe.
        public var retry: TimeInterval = 1
        /// Missed probes in a row that make a device offline.
        public var missesForOffline = 2

        public init() {}
    }

    public var tuning: Tuning
    private var states: [ID: State] = [:]
    private var misses: [ID: Int] = [:]

    public init(tuning: Tuning = Tuning()) {
        self.tuning = tuning
    }

    public func state(of id: ID) -> State {
        states[id] ?? .checking
    }

    public mutating func record(_ answer: Answer, for id: ID) {
        switch answer {
        case .online(let address):
            states[id] = .online(address: address)
            misses[id] = nil
        case .otherDevice:
            states[id] = .otherDevice
            misses[id] = nil
        case .none:
            let count = (misses[id] ?? 0) + 1
            misses[id] = count
            if count >= tuning.missesForOffline { states[id] = .offline }
        }
    }

    /// Old answers are in doubt (another network, wake, the window is back):
    /// what was offline is checked anew, and every device gets its retry again.
    public mutating func recheck() {
        for (id, state) in states where state == .offline { states[id] = .checking }
        misses.removeAll()
    }

    /// Seconds from the end of a round over `ids` to the next one.
    public func delay(for ids: some Sequence<ID>) -> TimeInterval {
        var delay = tuning.interval
        for id in ids {
            if let count = misses[id], count < tuning.missesForOffline { return tuning.retry }
            if case .online = state(of: id) { continue }
            delay = tuning.offlineInterval
        }
        return delay
    }
}
