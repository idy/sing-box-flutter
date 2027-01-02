/*
 * SPDX-License-Identifier: GPL-3.0-or-later
 * TUN and CommandServer integration adapted from SagerNet/sing-box-for-android
 * (VPNService.kt / BoxService.kt), commit a548a7903e96266a0046018562c73b192edbfc18.
 * Copyright (C) 2022 by nekohasekai <contact-sagernet@sekai.icu>
 * Distributed without warranty under GPL v3 or later; see android/LICENSE.
 */
package dev.idy.sing_box_flutter

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.ServiceInfo
import android.net.IpPrefix
import android.net.InetAddresses
import android.net.VpnService
import android.os.Build
import android.os.ParcelFileDescriptor
import android.os.PowerManager
import io.nekohasekai.libbox.CommandServer
import io.nekohasekai.libbox.CommandServerHandler
import io.nekohasekai.libbox.Libbox
import io.nekohasekai.libbox.OverrideOptions
import io.nekohasekai.libbox.SystemProxyStatus
import io.nekohasekai.libbox.TunOptions
import java.util.concurrent.atomic.AtomicBoolean

class SingBoxVpnService : VpnService(), CommandServerHandler {
    @Volatile
    private var commandServer: CommandServer? = null // Written on NativeRuntime.worker only.
    private val stopCompletions = mutableListOf<() -> Unit>() // NativeRuntime.worker only.
    private lateinit var platform: AndroidPlatform
    private val fdLock = Any()
    private var tunnel: ParcelFileDescriptor? = null
    private val destroyed = AtomicBoolean(false)
    private val revoked = AtomicBoolean(false)
    private val idleReceiverRegistered = AtomicBoolean(false)
    private val runtimeStateLock = Any()
    private var currentRuntimeStatus: String? = null
    private var connectedAtMs: Long = 0L
    private var sessionName = "sing-box"

    internal data class NetworkHealth(
        val networkPaused: Boolean,
        val devicePaused: Boolean,
        val defaultInterface: String,
        val networkPath: String = "",
    )

    // Test-only seams for Robolectric lifecycle verification without loading JNI.
    internal var pauseOverride: (() -> Unit)? = null
    internal var wakeOverride: (() -> Unit)? = null
    internal var resetNetworkOverride: (() -> Unit)? = null

    private val idleReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context?, intent: Intent?) {
            if (intent?.action != PowerManager.ACTION_DEVICE_IDLE_MODE_CHANGED) return
            if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return
            val powerManager = getSystemService(PowerManager::class.java) ?: return
            handleDeviceIdleModeChanged(powerManager.isDeviceIdleMode)
        }
    }

    override fun onCreate() {
        super.onCreate()
        NativeRuntime.service = this
        platform = AndroidPlatform(this)
        registerIdleReceiver()
    }

    private fun registerIdleReceiver() {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.M) return
        if (!idleReceiverRegistered.compareAndSet(false, true)) return
        val filter = IntentFilter(PowerManager.ACTION_DEVICE_IDLE_MODE_CHANGED)
        try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                registerReceiver(idleReceiver, filter, Context.RECEIVER_NOT_EXPORTED)
            } else {
                @Suppress("DEPRECATION")
                registerReceiver(idleReceiver, filter)
            }
        } catch (_: Exception) {
            idleReceiverRegistered.set(false)
        }
    }

    private fun unregisterIdleReceiver() {
        if (!idleReceiverRegistered.compareAndSet(true, false)) return
        runCatching { unregisterReceiver(idleReceiver) }
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP) {
            NativeRuntime.worker.execute {
                if (NativeRuntime.service === this) {
                    NativeRuntime.stop()
                } else {
                    shutdownOnWorker()
                }
            }
            return START_NOT_STICKY
        }
        // Must enter foreground before waiting for the serialized Go startup.
        try {
            showNotification("Connecting")
        } catch (_: Exception) {
            NativeRuntime.invalidateStart()
            NativeRuntime.worker.execute { shutdownOnWorker("Android could not create the VPN foreground notification.") }
            return START_NOT_STICKY
        }
        publishRuntimeState("connecting", 0L)
        val request = NativeRuntime.takeStart()
        NativeRuntime.worker.execute {
            if (request == null || !NativeRuntime.isCurrent(request) || destroyed.get() || revoked.get()) {
                if (commandServer == null) shutdownOnWorker()
            } else {
                startOnWorker(request)
            }
        }
        // No configuration is persisted in an Intent; process death must require an explicit new start.
        return START_NOT_STICKY
    }

    private fun startOnWorker(request: NativeRuntime.StartRequest) {
        try {
            NativeRuntime.requireInitialized()
            if (prepare(this) != null) throw NativeFailure("permission_required", "VPN permission was revoked.")
            if (commandServer != null) throw NativeFailure("busy", "A native VPN is already running.")
            sessionName = request.name
            platform.start()
            val server = CommandServer(this, platform)
            commandServer = server // Retain before start so every partial startup is cleaned up.
            server.start()
            server.startOrReloadService(request.config, OverrideOptions())
            if (server.needWIFIState()) {
                throw NativeFailure("unsupported", "Wi-Fi SSID rules require permissions and are not supported by this backend.")
            }
            if (synchronized(fdLock) { tunnel == null }) {
                throw NativeFailure("tun_failed", "The native core did not establish the Android VPN tunnel.")
            }
            if (destroyed.get() || revoked.get() || !NativeRuntime.isCurrent(request)) {
                shutdownOnWorker()
                return
            }
            val nativeConnectedAt = invokeCounter(server, connectedAtMethod)
            val connectedAt = if (nativeConnectedAt > 0L) nativeConnectedAt else System.currentTimeMillis()
            showNotification("Connected")
            NativeRuntime.publish("connected")
            publishRuntimeState("connected", connectedAt)
        } catch (failure: NativeFailure) {
            shutdownOnWorker(failure.message)
        } catch (_: LinkageError) {
            shutdownOnWorker("Cannot load libbox 1.14.4 for this device ABI.")
        } catch (_: Exception) {
            shutdownOnWorker("The native core could not start the VPN. Check the configuration and Android VPN permission.")
        }
    }

    internal fun handleDeviceIdleModeChanged(idle: Boolean) {
        NativeRuntime.worker.execute {
            if (destroyed.get() || revoked.get()) return@execute
            if (idle) {
                val override = pauseOverride
                if (override != null) {
                    override()
                } else {
                    val server = commandServer ?: return@execute
                    runCatching { server.pause() }
                }
                val activeConnectedAt = synchronized(runtimeStateLock) {
                    if (currentRuntimeStatus == "connected") connectedAtMs else null
                }
                if (activeConnectedAt != null) {
                    publishRuntimeState("paused", activeConnectedAt)
                }
                NativeRuntime.publishLog("info", "sleep")
            } else {
                val wakeHook = wakeOverride
                if (wakeHook != null) {
                    wakeHook()
                } else {
                    val server = commandServer ?: return@execute
                    // native/mobile/engine.go Wake() already invokes ResetNetwork().
                    runCatching { server.wake() }
                }
                val activeConnectedAt = synchronized(runtimeStateLock) {
                    if (currentRuntimeStatus == "paused" || currentRuntimeStatus == "connected") connectedAtMs else null
                }
                if (activeConnectedAt != null) {
                    val nextStatus = if (platform.networkMonitor.isNetworkPaused) "paused" else "connected"
                    publishRuntimeState(nextStatus, activeConnectedAt)
                }
                NativeRuntime.publishLog("info", "wake")
            }
        }
    }

    internal fun resetNetworkOnWorker() {
        if (destroyed.get() || revoked.get()) return
        val override = resetNetworkOverride
        if (override != null) {
            override()
            NativeRuntime.publishLog("info", "network_reset")
            return
        }
        val server = commandServer ?: return
        server.resetNetwork()
        NativeRuntime.publishLog("info", "network_reset")
    }

    internal fun networkHealth(): NetworkHealth? {
        val server = commandServer ?: return null
        if (destroyed.get() || revoked.get()) return null
        val monitor = platform.networkMonitor
        val corePaused = invokeBoolean(server, isNetworkPausedMethod)
        val paused = corePaused || monitor.isNetworkPaused
        val devicePaused = invokeBoolean(server, isDevicePausedMethod)
        val coreInterface = invokeString(server, defaultInterfaceNameMethod)
        val iface = coreInterface.ifEmpty { monitor.currentInterfaceName }
        return NetworkHealth(paused, devicePaused, iface, monitor.currentNetworkPath)
    }

    internal fun getTraffic(): Map<String, Long> {
        val server = commandServer ?: return ZERO_TRAFFIC
        if (destroyed.get() || revoked.get()) return ZERO_TRAFFIC
        return mapOf(
            "uploadBytes" to invokeCounter(server, trafficUploadMethod),
            "downloadBytes" to invokeCounter(server, trafficDownloadMethod),
            "connectedAt" to invokeCounter(server, connectedAtMethod),
        )
    }

    internal fun requestStopOnWorker(completion: (() -> Unit)?) {
        if (completion != null) stopCompletions.add(completion)
        shutdownOnWorker()
    }

    /** The sole owner of native teardown. Never called synchronously inside a Go callback. */
    internal fun shutdownOnWorker(error: String? = null) {
        unregisterIdleReceiver()
        val wasActive = synchronized(runtimeStateLock) {
            currentRuntimeStatus == "connecting" || currentRuntimeStatus == "connected" || currentRuntimeStatus == "paused"
        }
        if (NativeRuntime.service === this && NativeRuntime.snapshot()["state"] != "disconnected") {
            NativeRuntime.publish("disconnecting")
        }
        if (wasActive) {
            publishRuntimeState("disconnecting", 0L)
        }
        val server = commandServer
        commandServer = null
        var closeFailed = false
        try { server?.closeService() } catch (_: Exception) { closeFailed = true }
        try { server?.close() } catch (_: Exception) { closeFailed = true }
        try { platform.close() } catch (_: Exception) { closeFailed = true }
        synchronized(fdLock) {
            try { tunnel?.close() } catch (_: Exception) { closeFailed = true }
            tunnel = null
        }
        if (NativeRuntime.service === this) {
            val message = error ?: if (closeFailed) "The VPN stopped, but a native resource reported a cleanup failure." else null
            if (message == null) NativeRuntime.publish("disconnected") else NativeRuntime.publish("error", message)
        }
        publishRuntimeState("disconnected", 0L)
        stopForeground(STOP_FOREGROUND_REMOVE)
        // NativeRuntime rejects starts while this instance exists. All delivered startIds
        // therefore belong to this same lifecycle; a newer STOP must not cancel destruction
        // and leave MethodChannel stop completions waiting forever.
        stopSelf()
    }

    internal fun publishRuntimeState(
        status: String,
        connectedAtMs: Long = 0L,
        updatedAtMs: Long = System.currentTimeMillis(),
        force: Boolean = false,
    ) {
        val effectiveConnectedAtMs = when (status) {
            "connected", "paused" -> connectedAtMs.coerceAtLeast(0L)
            else -> 0L
        }
        val shouldEmit = synchronized(runtimeStateLock) {
            val changed = force || currentRuntimeStatus != status || this.connectedAtMs != effectiveConnectedAtMs
            currentRuntimeStatus = status
            this.connectedAtMs = effectiveConnectedAtMs
            changed
        }
        if (shouldEmit) {
            persistAndBroadcastRuntimeState(this, status, effectiveConnectedAtMs, updatedAtMs)
        }
    }

    override fun onRevoke() {
        revoked.set(true)
        NativeRuntime.invalidateStart()
        NativeRuntime.worker.execute { shutdownOnWorker("Android revoked VPN permission.") }
        // super.onRevoke() calls stopSelf(); teardown is serialized above and onDestroy below.
        super.onRevoke()
    }

    internal fun dispatchRevoke() = onRevoke()

    override fun onDestroy() {
        destroyed.set(true)
        unregisterIdleReceiver()
        NativeRuntime.worker.execute {
            // Idempotent cleanup also covers a host calling stopService directly.
            val snapshot = NativeRuntime.snapshot()
            val state = snapshot["state"]
            val preserveError = if (state == "error") snapshot["message"] as? String else null
            shutdownOnWorker(preserveError)
            if (NativeRuntime.service === this) NativeRuntime.service = null
            val completions = stopCompletions.toList()
            stopCompletions.clear()
            completions.forEach { it() }
        }
        super.onDestroy()
    }

    internal fun openTunnel(options: TunOptions): Int = synchronized(fdLock) {
        if (prepare(this) != null || revoked.get() || destroyed.get()) error("VPN permission is missing or revoked")
        check(tunnel == null) { "Only one Android TUN inbound is supported" }
        check(!options.isHTTPProxyEnabled) { "The optional Android HTTP proxy is not supported" }
        val builder = Builder().setSession(sessionName).setMtu(options.mtu)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) builder.setMetered(false)
        val ipv4 = options.inet4Address
        while (ipv4.hasNext()) ipv4.next().let { builder.addAddress(it.address(), it.prefix()) }
        val ipv6 = options.inet6Address
        while (ipv6.hasNext()) ipv6.next().let { builder.addAddress(it.address(), it.prefix()) }
        if (options.autoRoute) {
            if (options.dnsMode.value != Libbox.DNSModeDisabled) {
                val dns = options.dnsServerAddress
                while (dns.hasNext()) builder.addDnsServer(dns.next())
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                val routes4 = options.inet4RouteAddress
                if (!routes4.hasNext() && options.inet4Address.hasNext()) builder.addRoute("0.0.0.0", 0)
                while (routes4.hasNext()) routes4.next().let { builder.addRoute(it.address(), it.prefix()) }
                val routes6 = options.inet6RouteAddress
                if (!routes6.hasNext() && options.inet6Address.hasNext()) builder.addRoute("::", 0)
                while (routes6.hasNext()) routes6.next().let { builder.addRoute(it.address(), it.prefix()) }
                val excluded4 = options.inet4RouteExcludeAddress
                while (excluded4.hasNext()) excluded4.next().let { builder.excludeRoute(IpPrefix(InetAddresses.parseNumericAddress(it.address()), it.prefix())) }
                val excluded6 = options.inet6RouteExcludeAddress
                while (excluded6.hasNext()) excluded6.next().let { builder.excludeRoute(IpPrefix(InetAddresses.parseNumericAddress(it.address()), it.prefix())) }
            } else {
                // libbox computes the route complement for Android versions without excludeRoute.
                val routes4 = options.inet4RouteRange
                while (routes4.hasNext()) routes4.next().let { builder.addRoute(it.address(), it.prefix()) }
                val routes6 = options.inet6RouteRange
                while (routes6.hasNext()) routes6.next().let { builder.addRoute(it.address(), it.prefix()) }
            }
        }
        val include = options.includePackage
        val exclude = options.excludePackage
        check(!(include.hasNext() && exclude.hasNext())) { "Cannot combine allowed and excluded applications" }
        // Missing package names fail startup rather than silently changing the requested routing policy.
        while (include.hasNext()) builder.addAllowedApplication(include.next())
        while (exclude.hasNext()) builder.addDisallowedApplication(exclude.next())
        builder.setUnderlyingNetworks(platform.networkMonitor.currentNetwork?.let { arrayOf(it) })
        val descriptor = builder.establish() ?: error("Android refused to establish the VPN tunnel")
        tunnel = descriptor
        // libbox duplicates this descriptor; Kotlin retains and closes the original after the core stops.
        descriptor.fd
    }

    private fun showNotification(state: String) {
        val manager = getSystemService(NotificationManager::class.java)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            manager.createNotificationChannel(NotificationChannel(CHANNEL_ID, "VPN connection", NotificationManager.IMPORTANCE_LOW))
        }
        val builder = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) Notification.Builder(this, CHANNEL_ID)
            else @Suppress("DEPRECATION") Notification.Builder(this)
        val stop = PendingIntent.getService(this, 0, Intent(this, SingBoxVpnService::class.java).setAction(ACTION_STOP),
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE)
        builder.setSmallIcon(android.R.drawable.stat_sys_warning)
            .setContentTitle(NativeRuntime.notificationTitle)
            .setContentText(state).setCategory(Notification.CATEGORY_SERVICE)
            .setOngoing(true).setOnlyAlertOnce(true)
            .addAction(Notification.Action.Builder(null, "Disconnect", stop).build())
        packageManager.getLaunchIntentForPackage(packageName)?.let { launch ->
            builder.setContentIntent(PendingIntent.getActivity(this, 1, launch, PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE))
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            startForeground(NOTIFICATION_ID, builder.build(), ServiceInfo.FOREGROUND_SERVICE_TYPE_SYSTEM_EXEMPTED)
        } else startForeground(NOTIFICATION_ID, builder.build())
    }

    override fun serviceStop() { NativeRuntime.worker.execute { NativeRuntime.stop() } }
    override fun serviceReload(): Unit = throw UnsupportedOperationException("Reload is unsupported; use stop and start")
    override fun getSystemProxyStatus() = SystemProxyStatus().apply { available = false; enabled = false }
    override fun setSystemProxyEnabled(enabled: Boolean): Unit = throw UnsupportedOperationException("System proxy is unsupported")
    override fun triggerNativeCrash(): Unit = throw UnsupportedOperationException("Native crash requests are disabled")
    override fun writeDebugMessage(message: String?) { /* Never forward unredacted native debug output. */ }
    override fun connectSSHAgent(): Int = throw UnsupportedOperationException("SSH agent integration is unsupported")

    companion object {
        internal const val ACTION_START = "dev.idy.sing_box_flutter.START"
        internal const val ACTION_STOP = "dev.idy.sing_box_flutter.STOP"
        const val RUNTIME_STATE_PREFS = "singbox_vpn_runtime_state"
        const val ACTION_VPN_STATE_CHANGED_SUFFIX = ".SINGBOX_VPN_STATE_CHANGED"
        const val EXTRA_STATUS = "status"
        const val EXTRA_CONNECTED_AT_MS = "connected_at_ms"
        const val EXTRA_UPDATED_AT_MS = "updated_at_ms"
        private const val CHANNEL_ID = "dev.idy.sing_box_flutter.vpn"
        private const val NOTIFICATION_ID = 0x5342
        internal val ZERO_TRAFFIC: Map<String, Long> = mapOf(
            "uploadBytes" to 0L,
            "downloadBytes" to 0L,
            "connectedAt" to 0L,
        )

        internal fun persistAndBroadcastRuntimeState(
            context: Context,
            status: String,
            connectedAtMs: Long,
            updatedAtMs: Long = System.currentTimeMillis(),
        ) {
            val effectiveConnectedAtMs = when (status) {
                "connected", "paused" -> connectedAtMs.coerceAtLeast(0L)
                else -> 0L
            }
            runCatching {
                context.getSharedPreferences(RUNTIME_STATE_PREFS, Context.MODE_PRIVATE)
                    .edit()
                    .putString(EXTRA_STATUS, status)
                    .putLong(EXTRA_CONNECTED_AT_MS, effectiveConnectedAtMs)
                    .putLong(EXTRA_UPDATED_AT_MS, updatedAtMs)
                    .apply()
            }
            runCatching {
                val pkg = context.packageName
                val intent = Intent("$pkg$ACTION_VPN_STATE_CHANGED_SUFFIX").apply {
                    setPackage(pkg)
                    putExtra(EXTRA_STATUS, status)
                    putExtra(EXTRA_CONNECTED_AT_MS, effectiveConnectedAtMs)
                    putExtra(EXTRA_UPDATED_AT_MS, updatedAtMs)
                }
                context.sendBroadcast(intent)
            }
        }

        // Selected cores expose monotonic traffic counters on CommandServer.
        // Cached reflection keeps legacy upstream libbox AARs source-compatible.
        private val trafficUploadMethod by lazy {
            runCatching { CommandServer::class.java.getMethod("trafficUploadBytes") }.getOrNull()
        }
        private val trafficDownloadMethod by lazy {
            runCatching { CommandServer::class.java.getMethod("trafficDownloadBytes") }.getOrNull()
        }
        private val connectedAtMethod by lazy {
            runCatching { CommandServer::class.java.getMethod("connectedAtMillis") }.getOrNull()
        }
        private val isNetworkPausedMethod by lazy {
            runCatching { CommandServer::class.java.getMethod("isNetworkPaused") }.getOrNull()
        }
        private val isDevicePausedMethod by lazy {
            runCatching { CommandServer::class.java.getMethod("isDevicePaused") }.getOrNull()
        }
        private val defaultInterfaceNameMethod by lazy {
            runCatching { CommandServer::class.java.getMethod("defaultInterfaceName") }.getOrNull()
        }

        internal fun invokeCounter(target: Any, method: java.lang.reflect.Method?): Long =
            runCatching { (method?.invoke(target) as? Number)?.toLong() }
                .getOrNull()
                ?.coerceAtLeast(0L) ?: 0L

        internal fun invokeBoolean(target: Any, method: java.lang.reflect.Method?): Boolean =
            runCatching { method?.invoke(target) as? Boolean }.getOrNull() ?: false

        internal fun invokeString(target: Any, method: java.lang.reflect.Method?): String =
            runCatching { method?.invoke(target) as? String }.getOrNull().orEmpty()
    }
}
