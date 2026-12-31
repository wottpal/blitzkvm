import Foundation
import JetKVMCore

/// The engine's callbacks, as closures. Video and audio come on the engine's
/// queue, everything else on the main one.
final class EngineBridge: EngineProcessDelegate {
    var onVideo: (AccessUnitHeader, Data) -> Void = { _, _ in }
    var onAudio: (Data) -> Void = { _ in }
    var onSnapshot: @MainActor (SessionSnapshot) -> Void = { _ in }
    var onStats: @MainActor ([String: Any]) -> Void = { _ in }
    var onCommandFailed: @MainActor (Int64, String) -> Void = { _, _ in }
    var onRestart: @MainActor () -> Void = {}

    func engine(_ engine: EngineProcess, didReceive header: AccessUnitHeader, data: Data) { onVideo(header, data) }
    func engine(_ engine: EngineProcess, didReceiveAudio frame: Data) { onAudio(frame) }
    func engine(_ engine: EngineProcess, didUpdate snapshot: SessionSnapshot) { MainActor.assumeIsolated { onSnapshot(snapshot) } }
    func engine(_ engine: EngineProcess, didUpdateStats stats: [String: Any]) { MainActor.assumeIsolated { onStats(stats) } }
    func engine(_ engine: EngineProcess, didFinishCommand id: Int64, error: String?, invalid: String?) {
        if let error, !error.isEmpty { MainActor.assumeIsolated { onCommandFailed(id, error) } }
    }
    func engineDidRestart(_ engine: EngineProcess, reason: String) { MainActor.assumeIsolated { onRestart() } }
}
