import Foundation

/// A KVM model BlitzKVM supports: how to recognize one, and how firmware gets
/// onto it. What a device can do isn't here: firmware lists it itself
/// (getFirmwareFeatures), on any model.
///
/// To add a model: give its firmware an SKU of its own (wottpal/kvm,
/// PORTING.md), add it to `all`, and pin its builds in `Firmware.json`. The
/// places that still know only the JetKVM are listed in docs/DEVICES.md.
public struct DeviceModel: Equatable, Identifiable {
    /// The name `Firmware.json` uses ("models").
    public let id: String
    /// As the app shows it.
    public let name: String
    /// What its firmware reports: each SKU that takes the same builds. One
    /// not listed gets no firmware until someone has checked that it does.
    let skus: Set<String>
    /// `uname -m` on it: no build goes to another kind of processor.
    public let machine: String
    public let firmware: FirmwareLayout

    /// Not JetKVM's Mini (jetkvm-mini-…), which is other hardware.
    public static let jetKVM = DeviceModel(
        id: "jetkvm", name: "JetKVM", skus: ["jetkvm-v2", "jetkvm-v2-sdmmc"], machine: "armv7l",
        firmware: FirmwareLayout(installed: "/userdata/jetkvm/bin/jetkvm_app", update: "/userdata/jetkvm/jetkvm_app.update",
                                 backup: "/userdata/jetkvm/jetkvm_app.backup"))

    public static let all = [jetKVM]

    /// The model that reports `sku` (`/device/status`, getLocalVersion), or
    /// nil for one this version doesn't know. Firmware before 0.5.11 reports
    /// none, and ran only on the JetKVM.
    public static func reporting(sku: String?) -> DeviceModel? {
        guard let sku, !sku.isEmpty else { return .jetKVM }
        return all.first { $0.skus.contains(sku) }
    }

    /// Why a build for this model can't go onto a device, from the output of
    /// `uname -m` there; nil when it can. The SKU is only what the firmware
    /// says it runs on.
    public func refusal(unameOutput: String) -> String? {
        let found = unameOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        return found == machine ? nil : "This isn't a \(name) (its processor is \(found.isEmpty ? "unknown" : found)). Nothing was installed."
    }
}

/// Where a model keeps its firmware, and the shell commands that check and
/// replace it.
public struct FirmwareLayout: Equatable {
    /// The build that runs.
    public let installed: String
    /// A build here takes its place at the next boot, as an update does.
    public let update: String
    /// The build before the last install; the boot guard (InstallGuard) puts
    /// it back.
    public let backup: String

    /// An upload that isn't checked yet.
    var part: String { update + ".part" }

    /// Prints the installed build's SHA-256 (JetKVMSSH.sha256 reads it).
    public var hashCommand: String { "sha256sum \(installed)" }

    /// Takes a gzipped build on standard input, and prints its SHA-256.
    public var uploadCommand: String { "gunzip -c > \(part) && sha256sum \(part)" }

    public var discardCommand: String { "rm -f \(part)" }

    /// Keeps the installed build as the backup, has the upload take its place
    /// and restarts; `arming` is a command to run before the restart. The
    /// reboot outlives the SSH session only with its output redirected: a
    /// write to the closed channel kills it.
    public func activateCommand(arming: String? = nil) -> String {
        "cp -f \(installed) \(backup) && mv -f \(part) \(update) && \(arming.map { $0 + " && " } ?? "")sync && "
            + "(sleep 1; reboot) > /dev/null 2>&1 &"
    }
}
