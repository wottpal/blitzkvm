import Combine
import Foundation
import Network

/// Tells, on the main queue, when this Mac's network changes: another set of
/// interfaces (a VPN's tunnel too) or gateways, or connectivity that came or
/// went. Path updates also come for nothing that matters here (several at
/// launch, a cost flag); those send nothing.
final class NetworkChanges {
    static let shared = NetworkChanges()

    var publisher: AnyPublisher<Void, Never> { subject.eraseToAnyPublisher() }
    private let subject = PassthroughSubject<Void, Never>()
    private let monitor = NWPathMonitor()

    private init() {
        var last: String?
        monitor.pathUpdateHandler = { [subject] path in
            let key = "\(path.status) \(path.availableInterfaces.map(\.name).sorted()) \(path.gateways.map { "\($0)" }.sorted())"
            DispatchQueue.main.async {
                defer { last = key }
                if let last, last != key { subject.send() }
            }
        }
        monitor.start(queue: DispatchQueue(label: "network-changes"))
    }
}
