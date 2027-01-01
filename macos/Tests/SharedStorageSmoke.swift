// SPDX-License-Identifier: GPL-3.0-or-later
import Foundation

/// Exercises macOS identifier acceptance without touching real App Group containers.
@main
struct SharedStorageSmoke {
    static func main() throws {
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        for group in ["group.com.example.shared", "ABCDE12345.com.example.shared"] {
            let container = temporary.appendingPathComponent(UUID().uuidString, isDirectory: true)
            var requested: String?
            let storage = try TunnelStorage(appGroup: group, containerURL: { identifier in
                requested = identifier
                return container
            })
            precondition(requested == group && storage.appGroup == group)
            let saved = try storage.saveConfiguration("{}", name: "Storage smoke", coreFingerprint: String(repeating: "a", count: 64))
            let loaded = try storage.loadConfiguration()
            precondition(loaded.sessionID == saved.sessionID)
            let attributes = try FileManager.default.attributesOfItem(atPath: storage.root.path)
            precondition((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o700)
            try storage.resetLifecycleJournal(sessionID: saved.sessionID)
            try storage.appendLifecycleEvent("sleep", sessionID: saved.sessionID)
            try storage.appendLifecycleEvent("not_allowed_secret_token", sessionID: saved.sessionID)
            try storage.appendLifecycleEvent("wake", sessionID: saved.sessionID)
            try storage.appendLifecycleEvent("network_reset", sessionID: saved.sessionID)
            let journal = storage.readLifecycleJournal()
            precondition(journal?.sessionID == saved.sessionID && journal?.lastSeq == 3)
            precondition(journal?.events.map(\.event) == ["sleep", "wake", "network_reset"])

            let suiteName = "dev.idy.sing_box_flutter.smoke.\(UUID().uuidString)"
            guard let defaults = UserDefaults(suiteName: suiteName) else {
                fatalError("Could not create isolated UserDefaults suite.")
            }
            defer { defaults.removePersistentDomain(forName: suiteName) }
            storage.writeWidgetState(TunnelStatus("connecting"), connectedAtMs: 0, nowMs: 1000, userDefaults: defaults)
            precondition(defaults.string(forKey: "singbox_vpn_status") == "connecting")
            precondition((defaults.object(forKey: "singbox_connected_at_ms") as? NSNumber)?.int64Value == 0)
            precondition((defaults.object(forKey: "singbox_status_updated_ms") as? NSNumber)?.int64Value == 1000)

            storage.writeWidgetState(TunnelStatus("connected", status: "connected", networkPaused: false, devicePaused: false), connectedAtMs: 1_700_000_000_123, nowMs: 2000, userDefaults: defaults)
            precondition(defaults.string(forKey: "singbox_vpn_status") == "connected")
            precondition((defaults.object(forKey: "singbox_connected_at_ms") as? NSNumber)?.int64Value == 1_700_000_000_123)
            precondition((defaults.object(forKey: "singbox_status_updated_ms") as? NSNumber)?.int64Value == 2000)

            storage.writeWidgetState(TunnelStatus("connected", status: "paused", networkPaused: false, devicePaused: true), connectedAtMs: 1_700_000_000_123, nowMs: 3000, userDefaults: defaults)
            precondition(defaults.string(forKey: "singbox_vpn_status") == "paused")
            precondition((defaults.object(forKey: "singbox_connected_at_ms") as? NSNumber)?.int64Value == 1_700_000_000_123)
            precondition((defaults.object(forKey: "singbox_status_updated_ms") as? NSNumber)?.int64Value == 3000)

            storage.writeWidgetState(TunnelStatus("disconnecting"), connectedAtMs: 1_700_000_000_123, nowMs: 4000, userDefaults: defaults)
            precondition(defaults.string(forKey: "singbox_vpn_status") == "disconnecting")
            precondition((defaults.object(forKey: "singbox_connected_at_ms") as? NSNumber)?.int64Value == 0)

            storage.writeWidgetState(TunnelStatus("error", message: "boom"), connectedAtMs: 1_700_000_000_123, nowMs: 5000, userDefaults: defaults)
            precondition(defaults.string(forKey: "singbox_vpn_status") == "disconnected")
            precondition((defaults.object(forKey: "singbox_connected_at_ms") as? NSNumber)?.int64Value == 0)
            precondition((defaults.object(forKey: "singbox_status_updated_ms") as? NSNumber)?.int64Value == 5000)
        }
        var emptyLookupCalled = false
        do {
            _ = try TunnelStorage(appGroup: "", containerURL: { _ in
                emptyLookupCalled = true
                return temporary
            })
            fatalError("Empty App Group identifier accepted.")
        } catch let failure as TunnelFailure {
            precondition(failure.code == "app_group_unavailable" && !emptyLookupCalled)
        }
        do {
            _ = try TunnelStorage(appGroup: "ABCDE12345.com.example.shared", containerURL: { _ in nil })
            fatalError("Missing App Group container accepted.")
        } catch let failure as TunnelFailure {
            precondition(failure.code == "app_group_unavailable")
        }
        let inaccessible = temporary.appendingPathComponent("not-a-directory")
        try Data().write(to: inaccessible)
        do {
            _ = try TunnelStorage(appGroup: "ABCDE12345.com.example.shared", containerURL: { _ in inaccessible })
            fatalError("An inaccessible App Group container accepted.")
        } catch is TunnelFailure {
            fatalError("A valid Team-ID group was rejected before its container access was checked.")
        } catch {
            // A non-nil guessed macOS container URL does not prove usable access.
        }
        print("macOS shared storage: both App Group formats accepted; empty, missing and inaccessible containers rejected.")
    }
}
