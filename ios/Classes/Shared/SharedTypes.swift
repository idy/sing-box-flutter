// SPDX-License-Identifier: GPL-3.0-or-later
import CoreFoundation
import Foundation

struct TunnelFailure: LocalizedError {
    let code: String
    let message: String
    var errorDescription: String? { message }

    static let notInitialized = TunnelFailure(code: "not_initialized", message: "Call initialize before using this method.")
    static let invalidArguments = TunnelFailure(code: "invalid_arguments", message: "Required arguments are missing or invalid.")
    static let invalidConfig = TunnelFailure(code: "invalid_config", message: "The configuration is invalid or uses features unavailable in this core. Check it locally without sharing credentials.")
    static let busy = TunnelFailure(code: "busy", message: "Stop the current tunnel before starting or changing its configuration.")
    static let storage = TunnelFailure(code: "storage_error", message: "The App Group configuration or state could not be accessed.")
    static let coreMismatch = TunnelFailure(code: "core_mismatch", message: "The bundled core metadata does not match the installed core. Rebuild the app and extension with the same native artifact.")
    static let unsupported = TunnelFailure(code: "unsupported", message: "This feature is not supported by this Apple backend.")
}

struct TunnelStatus: Codable {
    let state: String
    let message: String?
    let sessionID: String?
    let status: String?
    let networkPaused: Bool?
    let devicePaused: Bool?
    let reasserting: Bool?
    let defaultInterface: String?
    let networkPath: String?

    init(
        _ state: String,
        message: String? = nil,
        sessionID: String? = nil,
        status: String? = nil,
        networkPaused: Bool? = nil,
        devicePaused: Bool? = nil,
        reasserting: Bool? = nil,
        defaultInterface: String? = nil,
        networkPath: String? = nil
    ) {
        self.state = state
        self.message = message.map { String($0.prefix(240)) }
        self.sessionID = sessionID
        self.status = status
        self.networkPaused = networkPaused
        self.devicePaused = devicePaused
        self.reasserting = reasserting
        self.defaultInterface = Self.sanitizeInterfaceName(defaultInterface)
        self.networkPath = Self.sanitizeNetworkPath(networkPath)
    }

    static func sanitizeInterfaceName(_ raw: String?) -> String? {
        guard let raw else { return nil }
        if raw.isEmpty { return "" }
        guard raw.count <= 64 else { return "" }
        for scalar in raw.unicodeScalars {
            let value = scalar.value
            let allowed = (value >= 0x30 && value <= 0x39)
                || (value >= 0x41 && value <= 0x5A)
                || (value >= 0x61 && value <= 0x7A)
                || value == 0x5F || value == 0x2D || value == 0x2E || value == 0x3A
            if !allowed { return "" }
        }
        return raw
    }

    /// Strict allowlist for sanitized NWPath diagnostic summaries (status,
    /// interface names/indices/types, and boolean flags only — never IPs,
    /// SSIDs, gateways, or credentials).
    static func sanitizeNetworkPath(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        guard raw.count <= 160 else { return nil }
        for scalar in raw.unicodeScalars {
            let value = scalar.value
            let allowed = value == 0x20 // space
                || (value >= 0x30 && value <= 0x39) // 0-9
                || (value >= 0x41 && value <= 0x5A) // A-Z
                || (value >= 0x61 && value <= 0x7A) // a-z
                || value == 0x5F || value == 0x2D || value == 0x2E || value == 0x2C // _ - . ,
                || value == 0x3A || value == 0x23 || value == 0x3D // : # =
                || value == 0x28 || value == 0x29 || value == 0x5B || value == 0x5D // ( ) [ ]
                || value == 0x2F // /
            if !allowed { return nil }
        }
        return raw
    }

    var event: [String: Any] {
        var value: [String: Any] = ["type": "status", "state": state]
        if let message { value["message"] = message }
        if let status { value["status"] = status }
        if let networkPaused { value["networkPaused"] = networkPaused }
        if let devicePaused { value["devicePaused"] = devicePaused }
        if let reasserting { value["reasserting"] = reasserting }
        if let defaultInterface = Self.sanitizeInterfaceName(defaultInterface), !defaultInterface.isEmpty {
            value["defaultInterface"] = defaultInterface
        }
        if let networkPath = Self.sanitizeNetworkPath(networkPath) {
            value["networkPath"] = networkPath
        }
        return value
    }
}

/// Lightweight cross-process widget sync contract written into App Group UserDefaults.
enum TunnelWidgetSync {
    static let statusKey = "singbox_vpn_status"
    static let connectedAtMsKey = "singbox_connected_at_ms"
    static let updatedAtMsKey = "singbox_status_updated_ms"

    static func widgetStatus(
        state: String,
        engineStatus: String? = nil,
        networkPaused: Bool = false,
        devicePaused: Bool = false
    ) -> String {
        switch state {
        case "connected":
            if devicePaused || networkPaused || engineStatus == "paused" || engineStatus == "network_paused" {
                return "paused"
            }
            return "connected"
        case "connecting":
            return "connecting"
        case "disconnecting":
            return "disconnecting"
        case "paused":
            return "paused"
        default:
            // Terminal states ("disconnected", "error", etc.) map to "disconnected"
            // so home-screen widgets never remain stuck showing an active tunnel.
            return "disconnected"
        }
    }

    static func effectiveConnectedAtMs(widgetStatus: String, connectedAtMs: Int64) -> Int64 {
        switch widgetStatus {
        case "connected", "paused":
            return max(0, connectedAtMs)
        default:
            return 0
        }
    }
}

struct TunnelLifecycleEvent: Codable, Equatable {
    let seq: Int64
    let event: String

    static let allowedEvents: Set<String> = [
        "default_interface_changed",
        "sleep",
        "wake",
        "network_reset",
        "network_paused",
    ]

    var logEvent: [String: Any] {
        ["type": "log", "level": "info", "message": event]
    }
}

struct TunnelLifecycleJournal: Codable, Equatable {
    static let maxEntries = 32

    let sessionID: String?
    let lastSeq: Int64
    let events: [TunnelLifecycleEvent]
}

enum DarwinLifecycleNotifier {
    static func notificationName(forAppGroup appGroup: String) -> String {
        let sanitized = appGroup.unicodeScalars.map { scalar -> String in
            let value = scalar.value
            let allowed = (value >= 0x30 && value <= 0x39)
                || (value >= 0x41 && value <= 0x5A)
                || (value >= 0x61 && value <= 0x7A)
                || value == 0x2E || value == 0x2D || value == 0x5F
            return allowed ? String(scalar) : "_"
        }.joined()
        return "dev.idy.sing_box_flutter.lifecycle.\(sanitized)"
    }

    static func post(name: String) {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        CFNotificationCenterPostNotification(center, CFNotificationName(name as CFString), nil, nil, true)
    }
}

final class DarwinLifecycleObserver {
    private static let lock = NSLock()
    private static let observerToken = NSObject()
    private static var handlers: [String: [UUID: () -> Void]] = [:]

    private let name: String
    private let token = UUID()

    init(name: String, handler: @escaping () -> Void) {
        self.name = name
        Self.lock.lock()
        let needsRegister = Self.handlers[name]?.isEmpty ?? true
        Self.handlers[name, default: [:]][token] = handler
        Self.lock.unlock()
        if needsRegister {
            let center = CFNotificationCenterGetDarwinNotifyCenter()
            CFNotificationCenterAddObserver(
                center,
                Unmanaged.passUnretained(Self.observerToken).toOpaque(),
                Self.callback,
                name as CFString,
                nil,
                .deliverImmediately
            )
        }
    }

    func invalidate() {
        Self.lock.lock()
        Self.handlers[name]?.removeValue(forKey: token)
        let isEmpty = Self.handlers[name]?.isEmpty ?? true
        if isEmpty {
            Self.handlers.removeValue(forKey: name)
        }
        Self.lock.unlock()
        if isEmpty {
            let center = CFNotificationCenterGetDarwinNotifyCenter()
            CFNotificationCenterRemoveObserver(
                center,
                Unmanaged.passUnretained(Self.observerToken).toOpaque(),
                CFNotificationName(name as CFString),
                nil
            )
        }
    }

    deinit {
        invalidate()
    }

    private static let callback: CFNotificationCallback = { _, _, cfName, _, _ in
        guard let cfName else { return }
        let name = cfName.rawValue as String
        DarwinLifecycleObserver.lock.lock()
        let callbacks = DarwinLifecycleObserver.handlers[name].map { Array($0.values) } ?? []
        DarwinLifecycleObserver.lock.unlock()
        for callback in callbacks {
            callback()
        }
    }
}

/// Pure, Foundation-only policy for Apple Network Extension interface selection,
/// DNS cache clear debouncing, and provider status resolution.
enum ApplePathPolicy {
    enum PathStatus: Equatable {
        case satisfied
        case requiresConnection
        case unsatisfied
    }

    struct PathInterface: Equatable {
        let name: String
        let index: Int32
    }

    enum PathDecision: Equatable {
        /// A concrete physical uplink interface was selected (either directly
        /// from NWPath.availableInterfaces or from a live physical fallback
        /// when NWPath reported only the VPN's own virtual tunnel).
        case physical(PathInterface)
        /// NWPath is usable (.satisfied / .requiresConnection) and lists only
        /// virtual tunnel interfaces (utun* / ownInterfaces); preserve the
        /// existing physical uplink instead of falsely triggering network_paused.
        case preserve(PathInterface)
        /// The path is .unsatisfied or no usable physical uplink exists.
        case offline
    }

    static let defaultDNSCacheDebounceInterval: TimeInterval = 1.5

    static func isUsable(_ status: PathStatus) -> Bool {
        status == .satisfied || status == .requiresConnection
    }

    static func isVirtualTunnelInterface(_ name: String, ownInterfaces: Set<String>) -> Bool {
        ownInterfaces.contains(name) || name.hasPrefix("utun")
    }

    static func filterPhysicalInterfaces(
        status: PathStatus,
        availableInterfaces: [PathInterface],
        ownInterfaces: Set<String>
    ) -> [PathInterface] {
        guard isUsable(status) else { return [] }
        return availableInterfaces.filter { !isVirtualTunnelInterface($0.name, ownInterfaces: ownInterfaces) }
    }

    static func selectPhysicalInterface(
        status: PathStatus,
        availableInterfaces: [PathInterface],
        ownInterfaces: Set<String>
    ) -> PathInterface? {
        filterPhysicalInterfaces(
            status: status,
            availableInterfaces: availableInterfaces,
            ownInterfaces: ownInterfaces
        ).first
    }

    /// Resolves how a new NWPath update should affect the active physical uplink.
    ///
    /// On iOS/macOS, once a Packet Tunnel installs default routes onto its `utun*`
    /// interface (especially on IPv4-only Wi-Fi or dual-stack Global mode),
    /// `NWPathMonitor` may report `status == .satisfied` with `availableInterfaces`
    /// containing ONLY the virtual `utun*` interface. Treating that as offline
    /// permanently deadlocks sing-box in `network_paused`.
    ///
    /// When `status` is usable and `availableInterfaces` contains only virtual
    /// tunnel interfaces, this policy inspects live physical fallback interfaces
    /// (from `getifaddrs`) and the previously active physical interface:
    /// - Preserves `previousPhysicalInterface` with zero churn when it is still up.
    /// - Switches cleanly to a live physical fallback on Wi-Fi <-> Cellular handoff
    ///   or when recovering from an offline pause.
    /// - Keeps `previousPhysicalInterface` across transient enumeration gaps.
    /// Real `.unsatisfied` paths (e.g., Airplane Mode) always resolve to `.offline`.
    static func resolvePathDecision(
        status: PathStatus,
        availableInterfaces: [PathInterface],
        ownInterfaces: Set<String>,
        fallbackPhysicalInterfaces: [PathInterface] = [],
        previousPhysicalInterface: PathInterface? = nil
    ) -> PathDecision {
        guard isUsable(status) else { return .offline }
        if let direct = filterPhysicalInterfaces(
            status: status,
            availableInterfaces: availableInterfaces,
            ownInterfaces: ownInterfaces
        ).first {
            return .physical(direct)
        }
        let hasVirtualInterface = availableInterfaces.contains {
            isVirtualTunnelInterface($0.name, ownInterfaces: ownInterfaces)
        }
        guard hasVirtualInterface else { return .offline }

        let safeFallbacks = fallbackPhysicalInterfaces.filter {
            !$0.name.isEmpty && $0.index > 0 && !isVirtualTunnelInterface($0.name, ownInterfaces: ownInterfaces)
        }
        if let prev = previousPhysicalInterface,
           !prev.name.isEmpty,
           prev.index > 0,
           !isVirtualTunnelInterface(prev.name, ownInterfaces: ownInterfaces) {
            if let matching = safeFallbacks.first(where: { $0.name == prev.name }) {
                return .preserve(matching)
            }
            if let replacement = safeFallbacks.first {
                return .physical(replacement)
            }
            return .preserve(prev)
        }
        if let firstFallback = safeFallbacks.first {
            return .physical(firstFallback)
        }
        return .offline
    }

    static func shouldClearDNSCache(
        previousNonEmptyInterface: String,
        nextInterface: String,
        wasPaused: Bool
    ) -> Bool {
        guard !nextInterface.isEmpty else { return false }
        if !previousNonEmptyInterface.isEmpty && previousNonEmptyInterface != nextInterface {
            return true
        }
        return wasPaused && !previousNonEmptyInterface.isEmpty
    }

    static func shouldAllowDebouncedAction(
        lastActionTime: TimeInterval,
        now: TimeInterval,
        minimumInterval: TimeInterval = defaultDNSCacheDebounceInterval
    ) -> Bool {
        now - lastActionTime >= minimumInterval
    }

    enum OSConnectionStatus: Equatable {
        case invalid
        case disconnected
        case connecting
        case connected
        case reasserting
        case disconnecting
    }

    static func isOSConnected(_ status: OSConnectionStatus) -> Bool {
        status == .connected || status == .reasserting
    }

    static func mappedOSStatus(_ status: OSConnectionStatus) -> TunnelStatus? {
        switch status {
        case .connecting:
            return TunnelStatus("connecting")
        case .connected:
            return TunnelStatus("connected")
        case .reasserting:
            // Apple Network Extension enters .reasserting while re-applying tunnel
            // network settings (e.g. DNS cache flush on Wi-Fi<->5G handoff or wake).
            // The tunnel session stays active, so keep state == "connected" to avoid
            // resetting connection timers/traffic counters or flashing "connecting".
            return TunnelStatus("connected", status: "reasserting", reasserting: true)
        case .disconnecting:
            return TunnelStatus("disconnecting")
        case .invalid, .disconnected:
            return nil
        }
    }

    static func resolveProviderStatus(
        osIsConnected: Bool,
        stopRequested: Bool,
        reply: TunnelStatus?,
        failed: Bool
    ) -> TunnelStatus? {
        guard !stopRequested, osIsConnected else { return nil }
        if !failed, let reply,
           ["disconnected", "connecting", "connected", "disconnecting", "error"].contains(reply.state) {
            return TunnelStatus(
                reply.state,
                message: reply.message,
                status: reply.status,
                networkPaused: reply.networkPaused,
                devicePaused: reply.devicePaused,
                reasserting: reply.reasserting,
                defaultInterface: reply.defaultInterface,
                networkPath: reply.networkPath
            )
        }
        return TunnelStatus("error", message: "The VPN extension is unresponsive.")
    }
}

struct TunnelConfiguration: Codable {
    let version: Int
    let sessionID: String
    let config: String
    let name: String
    let coreFingerprint: String?
}

struct TunnelTraffic: Codable, Equatable {
    let uploadBytes: Int64
    let downloadBytes: Int64
    let connectedAt: Int64

    static let zero = TunnelTraffic()

    init(uploadBytes: Int64 = 0, downloadBytes: Int64 = 0, connectedAt: Int64 = 0) {
        self.uploadBytes = max(0, uploadBytes)
        self.downloadBytes = max(0, downloadBytes)
        self.connectedAt = max(0, connectedAt)
    }

    var map: [String: Any] {
        [
            "uploadBytes": max(0, uploadBytes),
            "downloadBytes": max(0, downloadBytes),
            "connectedAt": max(0, connectedAt),
        ]
    }
}
