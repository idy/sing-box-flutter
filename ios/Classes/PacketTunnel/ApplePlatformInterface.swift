// SPDX-License-Identifier: GPL-3.0-or-later
// Platform integration adapted from SagerNet/sing-box-for-apple:
// Library/Network/ExtensionPlatformInterface.swift (GPL-3.0-or-later).
// Copyright (C) 2022 nekohasekai <contact-sagernet@sekai.icu>.
// See ios/NOTICE for pinned reference sources. Bindings target sing-box v1.14.4.
import Darwin
import Foundation
import Libbox
import Network
import NetworkExtension

final class ApplePlatformInterface: NSObject, LibboxPlatformInterfaceProtocol, LibboxCommandServerHandlerProtocol {
    private weak var provider: SingBoxPacketTunnelProvider?
    private let onLifecycleEvent: ((String) -> Void)?
    private let onNetworkPausedChanged: ((Bool) -> Void)?
    private let clock: () -> TimeInterval
    private let lock = NSLock()
    private let monitorQueue = DispatchQueue(label: "dev.idy.sing_box_flutter.network-monitor")
    private let settingsQueue = DispatchQueue(label: "dev.idy.sing_box_flutter.network-settings")
    private var monitor: NWPathMonitor?
    private var listener: LibboxInterfaceUpdateListenerProtocol?
    private var currentPath: Network.NWPath?
    private var networkSettings: NEPacketTunnelNetworkSettings?
    private var ownInterfaces = Set<String>()
    private var currentDefaultInterfaceName = ""
    private var currentDefaultInterfaceIndex: Int32 = -1
    private var lastNonEmptyInterfaceName = ""
    private var currentNetworkPathSummary = ""
    private var networkPaused = false
    private var hasPublishedPath = false
    private var lastDNSCacheClearTime: TimeInterval = -.infinity

    init(
        provider: SingBoxPacketTunnelProvider,
        onLifecycleEvent: ((String) -> Void)? = nil,
        onNetworkPausedChanged: ((Bool) -> Void)? = nil,
        clock: @escaping () -> TimeInterval = { Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1_000_000_000.0 }
    ) {
        self.provider = provider
        self.onLifecycleEvent = onLifecycleEvent
        self.onNetworkPausedChanged = onNetworkPausedChanged
        self.clock = clock
    }

    var hasTunnel: Bool {
        lock.lock(); defer { lock.unlock() }
        return networkSettings != nil
    }

    var defaultInterfaceName: String {
        lock.lock(); defer { lock.unlock() }
        return currentDefaultInterfaceName
    }

    var isNetworkPaused: Bool {
        lock.lock(); defer { lock.unlock() }
        return networkPaused
    }

    var networkPathSummary: String {
        lock.lock(); defer { lock.unlock() }
        return currentNetworkPathSummary
    }

    func openTun(_ options: LibboxTunOptionsProtocol?, ret0_: UnsafeMutablePointer<Int32>?) throws {
        guard let options, let ret0_, let provider else { throw TunnelFailure.invalidArguments }
        guard !hasTunnel else { throw TunnelFailure(code: "multiple_tun", message: "Only one TUN inbound is supported by the Network Extension backend.") }
        if !strings(options.getIncludePackage()).isEmpty || !strings(options.getExcludePackage()).isEmpty || options.getStrictRoute() {
            throw TunnelFailure(code: "unsupported_tun_option", message: "Per-app routing and strict_route are not supported by the Network Extension backend.")
        }
        let settings = NEPacketTunnelNetworkSettings(tunnelRemoteAddress: "127.0.0.1")
        settings.mtu = NSNumber(value: options.getMTU())

        let addresses4 = prefixes(options.getInet4Address())
        if !addresses4.isEmpty {
            let ipv4 = NEIPv4Settings(addresses: addresses4.map { $0.address() }, subnetMasks: addresses4.map { $0.mask() })
            if options.getAutoRoute() {
                // Match SagerNet/sing-box-for-apple: Apple NE natively supports
                // excludedRoutes, so use explicit route_address or NEIPv4Route.default()
                // plus excludedRoutes rather than expanding hundreds of CIDR complements.
                let explicit4 = prefixes(options.getInet4RouteAddress())
                if explicit4.isEmpty {
                    ipv4.includedRoutes = [NEIPv4Route.default()]
                } else {
                    ipv4.includedRoutes = explicit4.map {
                        NEIPv4Route(destinationAddress: $0.address(), subnetMask: $0.mask())
                    }
                }
                ipv4.excludedRoutes = prefixes(options.getInet4RouteExcludeAddress()).map {
                    NEIPv4Route(destinationAddress: $0.address(), subnetMask: $0.mask())
                }
            } else {
                ipv4.includedRoutes = prefixes(options.getInet4RouteRange()).map {
                    NEIPv4Route(destinationAddress: $0.address(), subnetMask: $0.mask())
                }
            }
            settings.ipv4Settings = ipv4
        }
        let addresses6 = prefixes(options.getInet6Address())
        if !addresses6.isEmpty {
            let ipv6 = NEIPv6Settings(addresses: addresses6.map { $0.address() }, networkPrefixLengths: addresses6.map { NSNumber(value: $0.prefix()) })
            if options.getAutoRoute() {
                let explicit6 = prefixes(options.getInet6RouteAddress())
                if explicit6.isEmpty {
                    ipv6.includedRoutes = [NEIPv6Route.default()]
                } else {
                    ipv6.includedRoutes = explicit6.map {
                        NEIPv6Route(destinationAddress: $0.address(), networkPrefixLength: NSNumber(value: $0.prefix()))
                    }
                }
                ipv6.excludedRoutes = prefixes(options.getInet6RouteExcludeAddress()).map {
                    NEIPv6Route(destinationAddress: $0.address(), networkPrefixLength: NSNumber(value: $0.prefix()))
                }
            } else {
                ipv6.includedRoutes = prefixes(options.getInet6RouteRange()).map {
                    NEIPv6Route(destinationAddress: $0.address(), networkPrefixLength: NSNumber(value: $0.prefix()))
                }
            }
            settings.ipv6Settings = ipv6
        }
        if options.getAutoRoute(), options.getDNSMode()?.value != LibboxDNSModeDisabled {
            let servers = strings(try options.getDNSServerAddress())
            if !servers.isEmpty {
                let dns = NEDNSSettings(servers: servers)
                dns.matchDomains = [""]
                dns.matchDomainsNoSearch = true
                settings.dnsSettings = dns
            }
        }
        if options.isHTTPProxyEnabled() {
            let proxy = NEProxySettings()
            let server = NEProxyServer(address: options.getHTTPProxyServer(), port: Int(options.getHTTPProxyServerPort()))
            proxy.httpServer = server
            proxy.httpsServer = server
            proxy.httpEnabled = true
            proxy.httpsEnabled = true
            proxy.exceptionList = strings(options.getHTTPProxyBypassDomain())
            let matchDomains = strings(options.getHTTPProxyMatchDomain())
            if !matchDomains.isEmpty { proxy.matchDomains = matchDomains }
            settings.proxySettings = proxy
        }
        try apply(settings, to: provider)
        // Use libbox's official utun descriptor lookup, also used by sing-box-for-apple.
        // libbox duplicates the descriptor in platformInterfaceWrapper.OpenInterface;
        // NEPacketTunnelFlow continues to own the original, which must not be closed here.
        let descriptor = LibboxGetTunnelFileDescriptor()
        guard descriptor >= 0 else {
            throw TunnelFailure(code: "tun_descriptor_unavailable", message: "The system did not expose the packet tunnel's file descriptor.")
        }
        lock.lock()
        networkSettings = settings
        lock.unlock()
        ret0_.pointee = descriptor
    }

    private func apply(_ settings: NEPacketTunnelNetworkSettings?, to provider: SingBoxPacketTunnelProvider) throws {
        let complete = DispatchSemaphore(value: 0)
        let reply = SettingsReply()
        provider.setTunnelNetworkSettings(settings) { error in
            reply.set(error)
            complete.signal()
        }
        guard complete.wait(timeout: .now() + 15) == .success else {
            throw TunnelFailure(code: "network_settings_timeout", message: "The system timed out while applying tunnel network settings.")
        }
        if reply.failed {
            throw TunnelFailure(code: "network_settings_failed", message: "The system rejected the tunnel network settings.")
        }
    }

    func startDefaultInterfaceMonitor(_ listener: LibboxInterfaceUpdateListenerProtocol?) throws {
        guard let listener else { throw TunnelFailure.invalidArguments }
        let monitor = NWPathMonitor()
        lock.lock()
        guard self.monitor == nil else { lock.unlock(); throw TunnelFailure.busy }
        self.monitor = monitor
        self.listener = listener
        lock.unlock()
        let firstPath = DispatchSemaphore(value: 0)
        monitor.pathUpdateHandler = { [weak self, weak monitor] path in
            guard let self, let monitor else { return }
            self.publish(path: path, expectedMonitor: monitor, force: false)
            firstPath.signal()
        }
        monitor.start(queue: monitorQueue)
        guard firstPath.wait(timeout: .now() + 5) == .success else {
            resetMonitor()
            throw TunnelFailure(code: "network_monitor_timeout", message: "The system did not provide an initial network path.")
        }
    }

    func closeDefaultInterfaceMonitor(_ listener: LibboxInterfaceUpdateListenerProtocol?) throws { resetMonitor() }

    func renotifyCurrentPath() {
        lock.lock()
        let currentMonitor = monitor
        lock.unlock()
        guard let currentMonitor else { return }
        monitorQueue.async { [weak self, weak currentMonitor] in
            guard let self, let currentMonitor else { return }
            let livePath = currentMonitor.currentPath
            // Always publish livePath — including when .unsatisfied with no interfaces —
            // so libbox accurately observes offline wake (networkPaused = true) instead
            // of falling back to a stale pre-sleep cachedPath.
            self.publish(path: livePath, expectedMonitor: currentMonitor, force: true)
        }
    }

    private func publish(path: Network.NWPath, expectedMonitor: NWPathMonitor, force: Bool) {
        let policyStatus = Self.policyStatus(path.status)
        let candidates = path.availableInterfaces.map {
            ApplePathPolicy.PathInterface(name: $0.name, index: Int32($0.index))
        }

        lock.lock()
        guard self.monitor === expectedMonitor else {
            lock.unlock()
            return
        }
        let ownedSnapshot = self.ownInterfaces
        lock.unlock()

        let directPhysical = ApplePathPolicy.filterPhysicalInterfaces(
            status: policyStatus,
            availableInterfaces: candidates,
            ownInterfaces: ownedSnapshot
        )
        let needsFallback = directPhysical.isEmpty
            && ApplePathPolicy.isUsable(policyStatus)
            && candidates.contains { ApplePathPolicy.isVirtualTunnelInterface($0.name, ownInterfaces: ownedSnapshot) }
        let fallbackInterfaces = needsFallback
            ? Self.discoverPhysicalInterfaces(excluding: ownedSnapshot)
            : []

        lock.lock()
        guard self.monitor === expectedMonitor, let listener = self.listener else {
            lock.unlock()
            return
        }
        self.currentPath = path
        let owned = self.ownInterfaces
        let previousInterface = self.currentDefaultInterfaceName
        let previousIndex = self.currentDefaultInterfaceIndex
        let previousNonEmpty = self.lastNonEmptyInterfaceName
        let wasPaused = self.networkPaused
        let hadPublished = self.hasPublishedPath

        let previousPhysical: ApplePathPolicy.PathInterface? = (!wasPaused && !previousInterface.isEmpty && previousIndex > 0)
            ? ApplePathPolicy.PathInterface(name: previousInterface, index: previousIndex)
            : nil
        let decision = ApplePathPolicy.resolvePathDecision(
            status: policyStatus,
            availableInterfaces: candidates,
            ownInterfaces: owned,
            fallbackPhysicalInterfaces: fallbackInterfaces,
            previousPhysicalInterface: previousPhysical
        )

        let pathNote: String?
        let nextInterface: String
        let nextIndex: Int32
        let nextPaused: Bool
        switch decision {
        case .physical(let selected):
            nextInterface = selected.name
            nextIndex = selected.index
            nextPaused = false
            pathNote = directPhysical.isEmpty ? "fallback=\(selected.name)#\(selected.index)" : nil
        case .preserve(let preserved):
            nextInterface = preserved.name
            nextIndex = preserved.index
            nextPaused = false
            pathNote = "preserve=\(preserved.name)#\(preserved.index)"
        case .offline:
            nextInterface = ""
            nextIndex = -1
            nextPaused = true
            pathNote = nil
        }

        let pathSummary = self.describe(path, note: pathNote)
        let interfaceChanged = nextInterface != previousInterface || nextIndex != previousIndex
        let shouldFlushDNS = ApplePathPolicy.shouldClearDNSCache(
            previousNonEmptyInterface: previousNonEmpty,
            nextInterface: nextInterface,
            wasPaused: wasPaused
        )

        self.currentDefaultInterfaceName = nextInterface
        self.currentDefaultInterfaceIndex = nextIndex
        if !nextInterface.isEmpty {
            self.lastNonEmptyInterfaceName = nextInterface
        }
        self.currentNetworkPathSummary = pathSummary
        self.networkPaused = nextPaused
        self.hasPublishedPath = true
        lock.unlock()

        listener.updateNetworkPath(pathSummary)
        switch decision {
        case .physical(let selected):
            listener.updateDefaultInterface(
                selected.name,
                interfaceIndex: selected.index,
                isExpensive: path.isExpensive,
                isConstrained: path.isConstrained
            )
            if hadPublished && interfaceChanged {
                onLifecycleEvent?("default_interface_changed")
            }
            if hadPublished && wasPaused {
                onNetworkPausedChanged?(false)
            }
            if shouldFlushDNS {
                clearDNSCacheDebounced()
            }
        case .preserve(let preserved):
            // Preserve the current physical uplink without triggering a false
            // network_paused deadlock or unnecessary DNS cache flush. Re-notify
            // libbox when explicitly forced (e.g. wake).
            if force {
                listener.updateDefaultInterface(
                    preserved.name,
                    interfaceIndex: preserved.index,
                    isExpensive: path.isExpensive,
                    isConstrained: path.isConstrained
                )
            }
        case .offline:
            listener.updateDefaultInterface("", interfaceIndex: -1, isExpensive: false, isConstrained: false)
            if !wasPaused {
                onLifecycleEvent?("network_paused")
                onNetworkPausedChanged?(true)
            }
        }
    }

    private func resetMonitor() {
        lock.lock()
        let old = monitor
        monitor = nil
        listener = nil
        currentPath = nil
        currentDefaultInterfaceName = ""
        currentDefaultInterfaceIndex = -1
        lastNonEmptyInterfaceName = ""
        currentNetworkPathSummary = ""
        networkPaused = false
        hasPublishedPath = false
        lock.unlock()
        old?.pathUpdateHandler = nil
        old?.cancel()
        // An in-flight callback retains its Go listener until it returns. Do not wait
        // here: Go can close the monitor while holding service/network locks.
    }

    func getInterfaces() throws -> LibboxNetworkInterfaceIteratorProtocol {
        lock.lock()
        let path = currentPath
        let owned = ownInterfaces
        lock.unlock()
        guard let path else { throw TunnelFailure(code: "network_monitor_unavailable", message: "The network path monitor is not running.") }
        guard ApplePathPolicy.isUsable(Self.policyStatus(path.status)) else { return NetworkInterfaceIterator([]) }
        var addressList: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addressList) == 0 else {
            throw TunnelFailure(code: "interfaces_unavailable", message: "System network interfaces could not be enumerated.")
        }
        defer { freeifaddrs(addressList) }
        var addresses: [String: [String]] = [:]
        var flags: [String: UInt32] = [:]
        var mtus: [String: Int32] = [:]
        var cursor = addressList
        while let entry = cursor?.pointee {
            let name = String(cString: entry.ifa_name)
            flags[name] = entry.ifa_flags
            if entry.ifa_addr?.pointee.sa_family == UInt8(AF_LINK), let data = entry.ifa_data {
                mtus[name] = Int32(data.assumingMemoryBound(to: if_data.self).pointee.ifi_mtu)
            }
            if let address = entry.ifa_addr, let mask = entry.ifa_netmask,
               let prefix = interfaceAddress(address, mask: mask) {
                addresses[name, default: []].append(prefix)
            }
            cursor = entry.ifa_next
        }
        let physicalInterfaces = path.availableInterfaces.filter {
            !ApplePathPolicy.isVirtualTunnelInterface($0.name, ownInterfaces: owned)
        }
        let interfaces: [LibboxNetworkInterface]
        if !physicalInterfaces.isEmpty {
            interfaces = physicalInterfaces.map { interface -> LibboxNetworkInterface in
                let value = LibboxNetworkInterface()
                value.name = interface.name
                value.index = Int32(interface.index)
                value.mtu = mtus[interface.name] ?? 1500
                value.flags = Int32(bitPattern: flags[interface.name] ?? 0)
                value.addresses = StringIterator(addresses[interface.name] ?? [])
                value.dnsServer = StringIterator([])
                value.gateway = StringIterator([])
                value.metered = path.isExpensive && path.usesInterfaceType(interface.type)
                switch interface.type {
                case .wifi: value.type = LibboxInterfaceTypeWIFI
                case .cellular: value.type = LibboxInterfaceTypeCellular
                case .wiredEthernet: value.type = LibboxInterfaceTypeEthernet
                default: value.type = LibboxInterfaceTypeOther
                }
                return value
            }
        } else {
            // When NWPathMonitor reports only our own utun* interface while the
            // path is still satisfied, synthesize physical uplinks from the
            // getifaddrs snapshot so libbox's InterfaceFinder keeps resolving them.
            let fallbackPhysical = Self.extractPhysicalInterfaces(
                addresses: addresses,
                flags: flags,
                excluding: owned
            )
            interfaces = fallbackPhysical.map { candidate -> LibboxNetworkInterface in
                let value = LibboxNetworkInterface()
                value.name = candidate.name
                value.index = candidate.index
                value.mtu = mtus[candidate.name] ?? 1500
                value.flags = Int32(bitPattern: flags[candidate.name] ?? 0)
                value.addresses = StringIterator(addresses[candidate.name] ?? [])
                value.dnsServer = StringIterator([])
                value.gateway = StringIterator([])
                value.metered = path.isExpensive || candidate.name.hasPrefix("pdp_ip")
                if candidate.name.hasPrefix("pdp_ip") {
                    value.type = LibboxInterfaceTypeCellular
                } else if candidate.name.hasPrefix("en") {
                    value.type = LibboxInterfaceTypeWIFI
                } else {
                    value.type = LibboxInterfaceTypeOther
                }
                return value
            }
        }
        return NetworkInterfaceIterator(interfaces)
    }

    private static func discoverPhysicalInterfaces(excluding owned: Set<String>) -> [ApplePathPolicy.PathInterface] {
        var addressList: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addressList) == 0 else { return [] }
        defer { freeifaddrs(addressList) }
        var addresses: [String: [String]] = [:]
        var flags: [String: UInt32] = [:]
        var cursor = addressList
        while let entry = cursor?.pointee {
            let name = String(cString: entry.ifa_name)
            flags[name] = entry.ifa_flags
            if let address = entry.ifa_addr, let mask = entry.ifa_netmask,
               let prefix = staticInterfaceAddress(address, mask: mask) {
                addresses[name, default: []].append(prefix)
            }
            cursor = entry.ifa_next
        }
        return extractPhysicalInterfaces(addresses: addresses, flags: flags, excluding: owned)
    }

    private static func extractPhysicalInterfaces(
        addresses: [String: [String]],
        flags: [String: UInt32],
        excluding owned: Set<String>
    ) -> [ApplePathPolicy.PathInterface] {
        let upAndRunning = UInt32(IFF_UP | IFF_RUNNING)
        let loopbackFlag = UInt32(IFF_LOOPBACK)
        let ignoredPrefixes = ["lo", "awdl", "llw", "anpi", "ap", "bridge", "ipsec", "gif", "stf", "XHC", "pktap", "feth", "vmenet"]

        var results: [ApplePathPolicy.PathInterface] = []
        for (name, ifaceFlags) in flags {
            guard (ifaceFlags & upAndRunning) == upAndRunning,
                  (ifaceFlags & loopbackFlag) == 0,
                  !ApplePathPolicy.isVirtualTunnelInterface(name, ownInterfaces: owned),
                  !ignoredPrefixes.contains(where: { name.hasPrefix($0) }) else {
                continue
            }
            guard let ifaceAddrs = addresses[name], ifaceAddrs.contains(where: isRoutablePrefix) else {
                continue
            }
            let idx = Int32(if_nametoindex(name))
            guard idx > 0 else { continue }
            results.append(ApplePathPolicy.PathInterface(name: name, index: idx))
        }
        return results.sorted { lhs, rhs in
            let lr = interfacePriority(lhs.name)
            let rr = interfacePriority(rhs.name)
            if lr != rr { return lr < rr }
            return lhs.name < rhs.name
        }
    }

    private static func interfacePriority(_ name: String) -> Int {
        if name.hasPrefix("en") { return 0 }
        if name.hasPrefix("pdp_ip") { return 1 }
        return 2
    }

    private static func isRoutablePrefix(_ prefix: String) -> Bool {
        let addr = prefix.split(separator: "/").first.map(String.init) ?? prefix
        if addr.isEmpty { return false }
        if addr.contains(":") {
            let lower = addr.lowercased()
            return lower != "::" && lower != "::1" && !lower.hasPrefix("fe80:") && !lower.hasPrefix("ff")
        }
        return !addr.hasPrefix("127.") && !addr.hasPrefix("169.254.") && !addr.hasPrefix("0.")
    }

    private func interfaceAddress(_ address: UnsafeMutablePointer<sockaddr>, mask: UnsafeMutablePointer<sockaddr>) -> String? {
        Self.staticInterfaceAddress(address, mask: mask)
    }

    private static func staticInterfaceAddress(_ address: UnsafeMutablePointer<sockaddr>, mask: UnsafeMutablePointer<sockaddr>) -> String? {
        let family = Int32(address.pointee.sa_family)
        guard family == AF_INET || family == AF_INET6 else { return nil }
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { return nil }
        let bits: Int
        if family == AF_INET {
            bits = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                $0.pointee.sin_addr.s_addr.nonzeroBitCount
            }
        } else {
            bits = mask.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) {
                withUnsafeBytes(of: $0.pointee.sin6_addr) { $0.reduce(0) { $0 + $1.nonzeroBitCount } }
            }
        }
        // A zone identifier is not accepted in the netip.Prefix strings consumed by libbox.
        return String(cString: host).components(separatedBy: "%")[0] + "/" + String(bits)
    }

    private static func policyStatus(_ status: Network.NWPath.Status) -> ApplePathPolicy.PathStatus {
        switch status {
        case .satisfied: return .satisfied
        case .requiresConnection: return .requiresConnection
        case .unsatisfied: return .unsatisfied
        @unknown default: return .unsatisfied
        }
    }

    private static func shortInterfaceType(_ type: NWInterface.InterfaceType) -> String {
        switch type {
        case .wifi: return "wifi"
        case .cellular: return "cell"
        case .wiredEthernet: return "eth"
        case .loopback: return "lo"
        case .other: return "other"
        @unknown default: return "unk"
        }
    }

    private func describe(_ path: Network.NWPath, note: String? = nil) -> String {
        let state: String
        switch path.status {
        case .satisfied: state = "satisfied"
        case .requiresConnection: state = "requires_connection"
        case .unsatisfied: state = "unsatisfied"
        @unknown default: state = "unavailable"
        }
        let ifaces = path.availableInterfaces.isEmpty
            ? "none"
            : path.availableInterfaces.map { "\($0.name)#\($0.index)(\(Self.shortInterfaceType($0.type)))" }.joined(separator: ",")
        var summary = "\(state) \(ifaces) ipv4=\(path.supportsIPv4) ipv6=\(path.supportsIPv6) exp=\(path.isExpensive) con=\(path.isConstrained)"
        if let note, !note.isEmpty {
            summary += " [\(note)]"
        }
        return summary
    }

    func clearDNSCache() {
        clearDNSCacheDebounced()
    }

    func clearDNSCacheDebounced(minimumInterval: TimeInterval = ApplePathPolicy.defaultDNSCacheDebounceInterval) {
        lock.lock()
        guard networkSettings != nil else {
            lock.unlock()
            return
        }
        let now = clock()
        guard ApplePathPolicy.shouldAllowDebouncedAction(
            lastActionTime: lastDNSCacheClearTime,
            now: now,
            minimumInterval: minimumInterval
        ) else {
            lock.unlock()
            return
        }
        lastDNSCacheClearTime = now
        lock.unlock()

        // DNS cache invalidation has no throwing API in libbox. Fail the tunnel if restoring
        // settings fails, instead of silently continuing without its DNS/routing policy.
        settingsQueue.async { [weak self] in
            guard let self, let provider = self.provider else { return }
            self.lock.lock()
            let settings = self.networkSettings
            self.lock.unlock()
            guard let settings else { return }
            provider.reasserting = true
            defer { provider.reasserting = false }
            do {
                try self.apply(nil, to: provider)
                try self.apply(settings, to: provider)
            } catch {
                self.lock.lock()
                let stillActive = self.networkSettings != nil
                self.lock.unlock()
                if stillActive {
                    provider.failFromPlatform()
                }
            }
        }
    }

    func prepareForShutdown() {
        lock.lock()
        networkSettings = nil
        lock.unlock()
    }

    func reset() {
        prepareForShutdown()
        resetMonitor()
        lock.lock()
        ownInterfaces.removeAll()
        lastDNSCacheClearTime = -.infinity
        lock.unlock()
        settingsQueue.sync {}
    }

    func usePlatformAutoDetectControl() -> Bool { false }
    func autoDetectControl(_ fd: Int32) throws { throw TunnelFailure.unsupported }
    func underNetworkExtension() -> Bool { true }
    func includeAllNetworks() -> Bool { provider?.protocolConfiguration.includeAllNetworks ?? false }
    func localDNSTransport() -> LibboxLocalDNSTransportProtocol? { nil }
    func readWIFIState() -> LibboxWIFIState? { nil }
    func tailscaleHostname() -> String {
        #if os(macOS)
        return "sing-box-macos"
        #else
        return "sing-box-ios"
        #endif
    }
    func registerMyInterface(_ name: String?) {
        guard let name, !name.isEmpty else { return }
        lock.lock()
        let inserted = ownInterfaces.insert(name).inserted
        let currentMonitor = monitor
        let cachedPath = currentPath
        lock.unlock()
        guard inserted, let currentMonitor, let cachedPath else { return }
        // RegisterMyInterface can run under native route/start locks. Refresh
        // asynchronously so the Go listener is never called back synchronously.
        monitorQueue.async { [weak self, weak currentMonitor] in
            guard let self, let currentMonitor else { return }
            self.publish(path: cachedPath, expectedMonitor: currentMonitor, force: false)
        }
    }

    func findConnectionOwner(_ ipProtocol: Int32, sourceAddress: String?, sourcePort: Int32, destinationAddress: String?, destinationPort: Int32) throws -> LibboxConnectionOwner { throw TunnelFailure.unsupported }
    func send(_ notification: LibboxNotification?) throws { throw TunnelFailure.unsupported }
    func cancelNotification(_ identifier: String?, typeID: Int32) throws { throw TunnelFailure.unsupported }
    func startNeighborMonitor(_ listener: LibboxNeighborUpdateListenerProtocol?) throws { throw TunnelFailure.unsupported }
    func closeNeighborMonitor(_ listener: LibboxNeighborUpdateListenerProtocol?) throws {} // Idempotent cleanup.
    func usePlatformShell() -> Bool { false }
    func checkPlatformShell() throws { throw TunnelFailure.unsupported }
    func openShellSession(_ user: LibboxPlatformUser?, command: String?, environ: LibboxStringIteratorProtocol?, term: String?, rows: Int32, cols: Int32) throws -> LibboxShellSessionProtocol { throw TunnelFailure.unsupported }
    func lookupUser(_ username: String?) throws -> LibboxPlatformUser { throw TunnelFailure.unsupported }
    func lookupSFTPServer(_ error: NSErrorPointer) -> String {
        error?.pointee = TunnelFailure.unsupported as NSError
        return ""
    }
    func readSystemSSHHostKey(_ error: NSErrorPointer) -> String {
        error?.pointee = TunnelFailure.unsupported as NSError
        return ""
    }
    func usePlatformBridge() -> Bool { false }
    func createBridge(_ options: LibboxBridgeOptions?) throws -> LibboxBridgeSessionProtocol { throw TunnelFailure.unsupported }

    // Command server callbacks run in the extension, without a Flutter engine.
    func serviceStop() throws { provider?.stopFromCore() }
    func serviceReload() throws { throw TunnelFailure.unsupported }
    func getSystemProxyStatus() throws -> LibboxSystemProxyStatus {
        let value = LibboxSystemProxyStatus()
        lock.lock(); defer { lock.unlock() }
        value.available = networkSettings?.proxySettings?.httpServer != nil
        value.enabled = networkSettings?.proxySettings?.httpEnabled ?? false
        return value
    }
    func setSystemProxyEnabled(_ enabled: Bool) throws { throw TunnelFailure.unsupported }
    func triggerNativeCrash() throws { throw TunnelFailure.unsupported }
    func connectSSHAgent(_ ret0_: UnsafeMutablePointer<Int32>?) throws { throw TunnelFailure.unsupported }
    func writeDebugMessage(_ message: String?) {} // Raw upstream diagnostics can contain auth URLs.

    private func strings(_ iterator: LibboxStringIteratorProtocol?) -> [String] {
        guard let iterator else { return [] }
        var values: [String] = []
        while iterator.hasNext() { values.append(iterator.next()) }
        return values
    }

    private func prefixes(_ iterator: LibboxRoutePrefixIteratorProtocol?) -> [LibboxRoutePrefix] {
        guard let iterator else { return [] }
        var values: [LibboxRoutePrefix] = []
        while iterator.hasNext() { if let value = iterator.next() { values.append(value) } }
        return values
    }
}

private final class SettingsReply {
    private let lock = NSLock()
    private var value = false
    var failed: Bool { lock.lock(); defer { lock.unlock() }; return value }
    func set(_ error: Error?) { lock.lock(); value = error != nil; lock.unlock() }
}

private final class StringIterator: NSObject, LibboxStringIteratorProtocol {
    private let values: [String]
    private var index = 0
    init(_ values: [String]) { self.values = values }
    func hasNext() -> Bool { index < values.count }
    func next() -> String {
        guard hasNext() else { return "" }
        defer { index += 1 }
        return values[index]
    }
    func len() -> Int32 { Int32(values.count) }
}

private final class NetworkInterfaceIterator: NSObject, LibboxNetworkInterfaceIteratorProtocol {
    private let values: [LibboxNetworkInterface]
    private var index = 0
    init(_ values: [LibboxNetworkInterface]) { self.values = values }
    func hasNext() -> Bool { index < values.count }
    func next() -> LibboxNetworkInterface? {
        guard hasNext() else { return nil }
        defer { index += 1 }
        return values[index]
    }
}
