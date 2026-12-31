import Network
import XCTest
@testable import ApprovalKit

final class RelayRedirectTests: XCTestCase {
    /// A server that sends every request on to itself under /stolen.
    private func redirector(_ hits: @escaping @Sendable (String) -> Void) throws -> (NWListener, () -> UInt16) {
        let listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { c in
            c.start(queue: .global())
            c.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, _ in
                let line = String(decoding: data ?? Data(), as: UTF8.self).split(separator: "\r\n").first.map(String.init) ?? ""
                hits(line)
                let port = listener.port?.rawValue ?? 0
                let answer = line.contains("/stolen") ? "HTTP/1.1 200 OK\r\ncontent-length: 2\r\nconnection: close\r\n\r\n{}"
                    : "HTTP/1.1 307 Temporary Redirect\r\nlocation: http://127.0.0.1:\(port)/stolen\r\ncontent-length: 0\r\nconnection: close\r\n\r\n"
                c.send(content: Data(answer.utf8), completion: .contentProcessed { _ in c.cancel() })
            }
        }
        listener.start(queue: .global())
        return (listener, { listener.port?.rawValue ?? 0 })
    }

    func testARedirectGetsNothing() async throws {
        let seen = Seen()
        let (listener, port) = try redirector { seen.add($0) }
        defer { listener.cancel() }
        for _ in 0..<100 where port() == 0 { try await Task.sleep(for: .milliseconds(10)) }
        let relay = RelayHTTP(base: URL(string: "http://127.0.0.1:\(port())")!, brokerID: "b")
        do {
            try await relay.enroll(box: Data([1]), pairing: Data([2]))
            XCTFail("the redirect was taken for an answer")
        } catch {}
        XCTAssertEqual(seen.lines.count, 1)
        XCTAssertFalse(seen.lines.contains { $0.contains("/stolen") })
    }

    private final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private var all: [String] = []
        func add(_ line: String) { lock.withLock { all.append(line) } }
        var lines: [String] { lock.withLock { all } }
    }
}
