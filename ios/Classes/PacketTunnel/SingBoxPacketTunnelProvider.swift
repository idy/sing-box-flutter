// SPDX-License-Identifier: GPL-3.0-or-later
// Uses the SagerNet sing-box-for-apple ExtensionProvider lifecycle as a reference.
// Copyright (C) 2022 nekohasekai <contact-sagernet@sekai.icu>.
import Foundation
import Libbox
import NetworkExtension
#if canImport(WidgetKit)
import WidgetKit
#endif

/// Subclass in the host's Packet Tunnel extension and select that subclass as its principal class.
/// This pod has no Flutter dependency. Only this extension process starts the sing-box service.
open class SingBoxPacketTunnelProvider: NEPacketTunnelProvider {
    private let coreQueue = DispatchQueue(label: "dev.idy.sing_box_flutter.packet-tunnel")
    private var storage: TunnelStorage?
    private var sessionID: String?
    private var commandServer: LibboxCommandServer?
    private var platform: ApplePlatformInterface?
    private var status = TunnelStatus("disconnected")
    private var connectedAtMs: Int64 = 0
    private var devicePaused = false
    private var transitioning = false

    override open func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        coreQueue.async {
            guard self.commandServer == nil, !self.transitioning else { completionHandler(TunnelFailure.busy); return }
            self.transitioning = true
            do {
                guard let configuration = self.protocolConfiguration as? NETunnelProviderProtocol,
                      let group = configuration.providerConfiguration?["appGroup"] as? String else {
                    throw TunnelFailure(code: "missing_app_group", message: "The VPN configuration does not contain an App Group identifier.")
                }
                let storage = try TunnelStorage(appGroup: group)
                self.storage = storage
                self.sessionID = storage.currentSessionID()
                // Loading migrates sessions saved before session.json existed. Associate
                // that ID before any check can fail, so the app accepts the error status.
                let saved = try storage.loadConfiguration()
                self.sessionID = saved.sessionID
                let capabilities = try CoreCapabilities.load()
                try NativeCore.verify(capabilities)
                try NativeCore.verifySession(saved.coreFingerprint, capabilities: capabilities)
                if let requestedSession = options?["sessionID"] as? String, requestedSession != saved.sessionID {
                    throw TunnelFailure(code: "stale_configuration", message: "The requested VPN configuration was replaced before startup.")
                }
                self.connectedAtMs = 0
                self.devicePaused = false
                self.setStatus("connecting")
                try? storage.resetLifecycleJournal(sessionID: saved.sessionID)
                try ConfigPreflight.check(saved.config, capabilities: capabilities, requireTUN: true)
                try NativeCore.setup(storage: storage)
                try NativeCore.check(saved.config)
                let platform = ApplePlatformInterface(
                    provider: self,
                    onLifecycleEvent: { [weak provider = self] event in
                        provider?.coreQueue.async {
                            provider?.recordLifecycleEvent(event)
                        }
                    },
                    onNetworkPausedChanged: { [weak provider = self] networkPaused in
                        provider?.coreQueue.async {
                            provider?.handleNetworkPausedChanged(networkPaused)
                        }
                    }
                )
                self.platform = platform
                var error: NSError?
                guard let server = LibboxNewCommandServer(platform, platform, &error), error == nil else {
                    throw TunnelFailure(code: "core_create_failed", message: "libbox could not create the tunnel service.")
                }
                self.commandServer = server
                // StartOrReloadService owns the core independently of Start's RPC listener.
                // App communication uses NE provider messages, so no Unix/TCP command
                // listener is opened (App Group paths can also exceed Unix socket limits).
                try server.startOrReloadService(saved.config, options: LibboxOverrideOptions())
                // A routing-only / proxy-only config must not masquerade as a packet tunnel.
                guard platform.hasTunnel else {
                    throw TunnelFailure(code: "missing_tun", message: "The configuration must start a TUN inbound in the Network Extension backend.")
                }
                let networkPaused = platform.isNetworkPaused
                self.setStatus(
                    "connected",
                    engineStatus: networkPaused ? "network_paused" : "connected",
                    networkPaused: networkPaused,
                    devicePaused: false,
                    defaultInterface: platform.defaultInterfaceName,
                    networkPath: platform.networkPathSummary
                )
                self.transitioning = false
                completionHandler(nil)
            } catch {
                let failure = error as? TunnelFailure ?? TunnelFailure(code: "core_start_failed", message: "sing-box could not start the tunnel. Check the configuration and extension capabilities.")
                self.connectedAtMs = 0
                self.devicePaused = false
                self.setStatus("error", message: failure.message)
                self.closeCore()
                self.setTunnelNetworkSettings(nil) { _ in
                    self.coreQueue.async {
                        self.transitioning = false
                        completionHandler(failure)
                    }
                }
            }
        }
    }

    override open func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        coreQueue.async {
            // Preserve an actionable startup failure when the OS follows it with stopTunnel.
            self.transitioning = true
            let preserveError = self.status.state == "error"
            if !preserveError { self.setStatus("disconnecting") }
            let closeFailed = self.closeCore()
            self.setTunnelNetworkSettings(nil) { _ in
                self.coreQueue.async {
                    if !preserveError {
                        self.setStatus(closeFailed ? "error" : "disconnected", message: closeFailed ? "sing-box reported an error while stopping the tunnel." : nil)
                    }
                    self.transitioning = false
                    completionHandler()
                }
            }
        }
    }

    /// Small, versioned messages are used only for control/status, never configuration or raw logs.
    override open func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)?) {
        coreQueue.async {
            guard messageData.count <= 4096,
                  let request = try? JSONSerialization.jsonObject(with: messageData) as? [String: Any],
                  request["version"] as? Int == 1,
                  let command = request["command"] as? String else {
                completionHandler?(self.messageError("invalid_message"))
                return
            }
            switch command {
            case "getStatus", "getHealth":
                completionHandler?(try? JSONEncoder().encode(self.currentTruthfulStatus()))
            case "getVersion":
                completionHandler?(try? JSONSerialization.data(withJSONObject: ["version": LibboxVersion()]))
            case "getTraffic":
                completionHandler?(try? JSONEncoder().encode(self.currentTraffic()))
            case "resetNetwork":
                guard self.status.state == "connected", let commandServer = self.commandServer else {
                    completionHandler?(try? JSONSerialization.data(withJSONObject: ["ok": true, "reset": false]))
                    return
                }
                let ok = self.resetNativeNetwork(commandServer)
                self.platform?.clearDNSCacheDebounced()
                self.recordLifecycleEvent("network_reset")
                completionHandler?(try? JSONSerialization.data(withJSONObject: ["ok": ok, "reset": ok]))
            default: completionHandler?(self.messageError("unsupported"))
            }
        }
    }

    override open func sleep(completionHandler: @escaping () -> Void) {
        coreQueue.async {
            self.commandServer?.pause()
            self.devicePaused = true
            if self.status.state == "connected" {
                let networkPaused = self.platform?.isNetworkPaused ?? false
                self.setStatus(
                    "connected",
                    message: self.status.message,
                    engineStatus: networkPaused ? "network_paused" : "paused",
                    networkPaused: networkPaused,
                    devicePaused: true,
                    defaultInterface: self.platform?.defaultInterfaceName ?? "",
                    networkPath: self.platform?.networkPathSummary
                )
            }
            self.recordLifecycleEvent("sleep")
            completionHandler()
        }
    }

    override open func wake() {
        coreQueue.async {
            guard let commandServer = self.commandServer else { return }
            // native/mobile/engine.go Wake() already invokes ResetNetwork().
            commandServer.wake()
            #if !SINGBOX_SELECTABLE_CORE
            // Legacy upstream libbox does not invoke ResetNetwork inside Wake.
            self.resetNativeNetwork(commandServer)
            #endif
            self.devicePaused = false
            self.platform?.renotifyCurrentPath()
            if self.status.state == "connected" {
                let networkPaused = self.platform?.isNetworkPaused ?? false
                self.setStatus(
                    "connected",
                    message: self.status.message,
                    engineStatus: networkPaused ? "network_paused" : "connected",
                    networkPaused: networkPaused,
                    devicePaused: false,
                    defaultInterface: self.platform?.defaultInterfaceName ?? "",
                    networkPath: self.platform?.networkPathSummary
                )
            }
            self.recordLifecycleEvent("wake")
        }
    }

    func stopFromCore() {
        // A libbox callback may be holding Go service locks. Never synchronously re-enter it.
        coreQueue.async {
            self.closeCore()
            self.setStatus("disconnected")
            self.cancelTunnelWithError(nil)
        }
    }

    func failFromPlatform() {
        coreQueue.async {
            // Never overwrite a user-initiated stop/disconnect transition with a
            // spurious settings-restore error from an overlapping DNS cache flush.
            guard self.status.state == "connected", !self.transitioning else { return }
            let failure = TunnelFailure(code: "network_settings_failed", message: "The system could not restore the tunnel's network settings.")
            self.setStatus("error", message: failure.message)
            self.closeCore()
            self.cancelTunnelWithError(failure)
        }
    }

    @discardableResult private func closeCore() -> Bool {
        var failed = false
        platform?.prepareForShutdown()
        if let commandServer {
            do { try commandServer.closeService() } catch { failed = true }
            commandServer.close()
        }
        commandServer = nil
        platform?.reset()
        platform = nil
        connectedAtMs = 0
        devicePaused = false
        reasserting = false
        return failed
    }

    private func currentTraffic() -> TunnelTraffic {
        #if SINGBOX_SELECTABLE_CORE
        guard status.state == "connected", let commandServer else { return .zero }
        return TunnelTraffic(
            uploadBytes: commandServer.trafficUploadBytes(),
            downloadBytes: commandServer.trafficDownloadBytes(),
            connectedAt: commandServer.connectedAtMillis()
        )
        #else
        return .zero
        #endif
    }

    @discardableResult
    private func resetNativeNetwork(_ commandServer: LibboxCommandServer) -> Bool {
        #if SINGBOX_SELECTABLE_CORE
        do {
            try commandServer.resetNetwork()
            return true
        } catch {
            return false
        }
        #else
        commandServer.resetNetwork()
        return true
        #endif
    }

    private func currentTruthfulStatus() -> TunnelStatus {
        guard status.state == "connected" else {
            return TunnelStatus(
                status.state,
                message: status.message,
                sessionID: sessionID,
                status: status.state,
                networkPaused: false,
                devicePaused: false,
                defaultInterface: platform?.defaultInterfaceName ?? "",
                networkPath: platform?.networkPathSummary
            )
        }
        guard let commandServer else {
            return TunnelStatus(
                "disconnected",
                message: "The tunnel engine is no longer running.",
                sessionID: sessionID,
                status: "disconnected",
                networkPaused: false,
                devicePaused: false,
                defaultInterface: ""
            )
        }
        #if SINGBOX_SELECTABLE_CORE
        let networkPaused = commandServer.isNetworkPaused() || (platform?.isNetworkPaused ?? false)
        let devicePaused = commandServer.isDevicePaused()
        let coreInterface = commandServer.defaultInterfaceName()
        let defaultInterface = coreInterface.isEmpty ? (platform?.defaultInterfaceName ?? "") : coreInterface
        #else
        let networkPaused = platform?.isNetworkPaused ?? false
        let devicePaused = self.devicePaused
        let defaultInterface = platform?.defaultInterfaceName ?? ""
        #endif
        let engineStatus: String
        if networkPaused {
            engineStatus = "network_paused"
        } else if devicePaused {
            engineStatus = "paused"
        } else {
            engineStatus = "connected"
        }
        return TunnelStatus(
            "connected",
            message: status.message,
            sessionID: sessionID,
            status: engineStatus,
            networkPaused: networkPaused,
            devicePaused: devicePaused,
            defaultInterface: defaultInterface,
            networkPath: platform?.networkPathSummary
        )
    }

    private func recordLifecycleEvent(_ event: String) {
        guard TunnelLifecycleEvent.allowedEvents.contains(event), let storage else { return }
        try? storage.appendLifecycleEvent(event, sessionID: sessionID)
        DarwinLifecycleNotifier.post(name: storage.lifecycleNotificationName)
    }

    private func handleNetworkPausedChanged(_ networkPaused: Bool) {
        guard status.state == "connected" else { return }
        let engineStatus: String
        if networkPaused {
            engineStatus = "network_paused"
        } else if devicePaused {
            engineStatus = "paused"
        } else {
            engineStatus = "connected"
        }
        setStatus(
            "connected",
            message: status.message,
            engineStatus: engineStatus,
            networkPaused: networkPaused,
            devicePaused: devicePaused,
            defaultInterface: platform?.defaultInterfaceName ?? "",
            networkPath: platform?.networkPathSummary
        )
    }

    private func currentConnectedAtMs(fallbackNowMs: Int64) -> Int64 {
        #if SINGBOX_SELECTABLE_CORE
        if let commandServer {
            let nativeMs = commandServer.connectedAtMillis()
            if nativeMs > 0 {
                return nativeMs
            }
        }
        #endif
        return connectedAtMs > 0 ? connectedAtMs : fallbackNowMs
    }

    private func setStatus(
        _ state: String,
        message: String? = nil,
        engineStatus: String? = nil,
        networkPaused: Bool? = nil,
        devicePaused: Bool? = nil,
        defaultInterface: String? = nil,
        networkPath: String? = nil
    ) {
        let nowMs = Int64(Date().timeIntervalSince1970 * 1000)
        if state == "connected" {
            connectedAtMs = currentConnectedAtMs(fallbackNowMs: nowMs)
        } else {
            connectedAtMs = 0
            self.devicePaused = false
        }
        status = TunnelStatus(
            state,
            message: message,
            sessionID: sessionID,
            status: engineStatus,
            networkPaused: networkPaused,
            devicePaused: devicePaused,
            defaultInterface: defaultInterface,
            networkPath: networkPath
        )
        try? storage?.writeStatus(status)
        storage?.writeWidgetState(status, connectedAtMs: connectedAtMs, nowMs: nowMs)
        reloadWidgetTimelines()
    }

    private func reloadWidgetTimelines() {
        #if canImport(WidgetKit)
        if #available(iOS 14.0, macOS 11.0, *) {
            WidgetCenter.shared.reloadAllTimelines()
        }
        #endif
    }

    private func messageError(_ code: String) -> Data? {
        try? JSONSerialization.data(withJSONObject: ["error": code])
    }
}
