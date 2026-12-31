// SPDX-License-Identifier: GPL-3.0-or-later
package dev.idy.sing_box_flutter

import android.content.Context
import android.content.Intent
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.net.NetworkInfo
import android.os.Looper
import android.os.PowerManager
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowNetwork
import org.robolectric.shadows.ShadowNetworkCapabilities
import org.robolectric.shadows.ShadowNetworkInfo
import java.util.concurrent.TimeUnit

/** These tests cover channel/lifecycle state without substituting a fake native core. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], manifest = Config.NONE)
class SingBoxFlutterPluginTest {
    private val plugin = SingBoxFlutterPlugin()

    @After
    fun cleanUp() {
        plugin.onCancel(null)
        NativeRuntime.worker.submit { NativeRuntime.stop() }.get(5, TimeUnit.SECONDS)
        shadowOf(Looper.getMainLooper()).idle()
    }

    @Test
    fun methodsRequireInitializationIncludingPermissionAndStatus() {
        listOf("getStatus", "getTraffic", "resetNetwork", "checkConfig", "start", "stop", "requestPermission").forEach { method ->
            val result = RecordingResult()
            plugin.onMethodCall(MethodCall(method, null), result)
            NativeRuntime.worker.submit {}.get(5, TimeUnit.SECONDS)
            shadowOf(Looper.getMainLooper()).idle()
            assertEquals("$method must not run before initialize", "not_initialized", result.errorCode)
            assertFalse(result.succeeded)
        }
    }

    @Test
    fun unknownMethodsAreNotImplemented() {
        val result = RecordingResult()
        plugin.onMethodCall(MethodCall("unknown", null), result)
        assertTrue(result.notImplemented)
    }

    @Test
    fun subscriberReceivesCurrentStateAndCancellationDoesNotDisconnect() {
        NativeRuntime.publish("connected")
        val first = RecordingSink()
        plugin.onListen(null, first)
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals("connected", first.events.single()["state"])
        plugin.onCancel(null)
        assertEquals("connected", NativeRuntime.snapshot()["state"])
        NativeRuntime.publish("disconnecting")
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(1, first.events.size)
    }

    @Test
    fun queuedEventsCannotReachCancelledOrReplacementSubscriptions() {
        val first = RecordingSink()
        val second = RecordingSink()
        plugin.onListen(null, first)
        NativeRuntime.publish("connecting")
        plugin.onCancel(null)
        plugin.onListen(null, second)
        shadowOf(Looper.getMainLooper()).idle()
        assertTrue(first.events.isEmpty())
        assertEquals(listOf("connecting"), second.events.map { it["state"] })
    }

    @Test
    fun stopWithoutAServiceIsIdempotentAndInvalidatesOlderStarts() {
        val request = NativeRuntime.StartRequest(0, "not a configuration", "test")
        NativeRuntime.worker.submit {
            NativeRuntime.stop()
            NativeRuntime.stop()
        }.get(5, TimeUnit.SECONDS)
        assertFalse(NativeRuntime.isCurrent(request))
        assertEquals("disconnected", NativeRuntime.snapshot()["state"])
    }

    @Test
    fun everyStopCompletionWaitsForServiceDestructionAndRunsOnce() {
        val controller = Robolectric.buildService(SingBoxVpnService::class.java).create()
        val service = controller.get()
        var completed = 0
        try {
            NativeRuntime.worker.submit {
                NativeRuntime.stop { completed++ }
                NativeRuntime.stop { completed++ }
            }.get(5, TimeUnit.SECONDS)
            assertEquals(0, completed)
            assertTrue(shadowOf(service).isStoppedBySelf)
            // Android must destroy the instance before a new VPN can be accepted.
            assertTrue(NativeRuntime.service === service)
        } finally {
            controller.destroy()
            NativeRuntime.worker.submit {}.get(5, TimeUnit.SECONDS)
        }
        assertEquals(2, completed)
        assertEquals(null, NativeRuntime.service)
        NativeRuntime.worker.submit { NativeRuntime.stop() }.get(5, TimeUnit.SECONDS)
        assertEquals(2, completed)
    }

    @Test
    fun trafficReturnsZerosWhenStoppedAndClampsNegativeCounters() {
        assertEquals(SingBoxVpnService.ZERO_TRAFFIC, NativeRuntime.traffic())
        val controller = Robolectric.buildService(SingBoxVpnService::class.java).create()
        try {
            val service = controller.get()
            assertEquals(SingBoxVpnService.ZERO_TRAFFIC, service.getTraffic())
            assertEquals(SingBoxVpnService.ZERO_TRAFFIC, NativeRuntime.traffic())
        } finally {
            controller.destroy()
            NativeRuntime.worker.submit {}.get(5, TimeUnit.SECONDS)
        }
        val fake = object {
            @Suppress("unused")
            fun positive(): Long = 4096L

            @Suppress("unused")
            fun negative(): Long = -12L
        }
        assertEquals(4096L, SingBoxVpnService.invokeCounter(fake, fake.javaClass.getMethod("positive")))
        assertEquals(0L, SingBoxVpnService.invokeCounter(fake, fake.javaClass.getMethod("negative")))
        assertEquals(0L, SingBoxVpnService.invokeCounter(fake, null))
    }

    @Test
    fun gomobileStringIteratorTracksRemainingValues() {
        val strings = NativeStrings(listOf("one", "two"))
        assertEquals(2, strings.len())
        assertEquals("one", strings.next())
        assertEquals(1, strings.len())
        assertEquals("two", strings.next())
        assertEquals(0, strings.len())
        assertFalse(strings.hasNext())
        assertEquals("", strings.next())
    }

    @Test
    fun dozeBroadcastPausesOnIdleWakesWithoutRedundantResetAndUnregistersOnDestroy() {
        val sink = RecordingSink()
        plugin.onListen(null, sink)
        shadowOf(Looper.getMainLooper()).idle()
        sink.events.clear()

        val controller = Robolectric.buildService(SingBoxVpnService::class.java).create()
        val service = controller.get()
        var pauses = 0
        var wakes = 0
        var resets = 0
        service.pauseOverride = { pauses++ }
        service.wakeOverride = { wakes++ }
        service.resetNetworkOverride = { resets++ }

        // Simulate an active connected session so Doze pause/wake also exercises widget sync.
        val connectedAt = 1_700_000_000_500L
        service.publishRuntimeState("connected", connectedAt, updatedAtMs = 1000L)

        val pm = service.getSystemService(PowerManager::class.java)
        val prefs = service.getSharedPreferences(SingBoxVpnService.RUNTIME_STATE_PREFS, Context.MODE_PRIVATE)
        try {
            // ShadowPowerManager.setIsDeviceIdleMode automatically broadcasts ACTION_DEVICE_IDLE_MODE_CHANGED.
            shadowOf(pm).setIsDeviceIdleMode(true)
            shadowOf(Looper.getMainLooper()).idle()
            NativeRuntime.worker.submit {}.get(5, TimeUnit.SECONDS)
            shadowOf(Looper.getMainLooper()).idle()
            assertEquals(1, pauses)
            assertEquals(0, wakes)
            assertEquals(0, resets)
            assertEquals("paused", prefs.getString(SingBoxVpnService.EXTRA_STATUS, null))
            assertEquals(connectedAt, prefs.getLong(SingBoxVpnService.EXTRA_CONNECTED_AT_MS, -1L))

            shadowOf(pm).setIsDeviceIdleMode(false)
            shadowOf(Looper.getMainLooper()).idle()
            NativeRuntime.worker.submit {}.get(5, TimeUnit.SECONDS)
            shadowOf(Looper.getMainLooper()).idle()
            assertEquals(1, pauses)
            assertEquals(1, wakes)
            // Engine Wake() already calls ResetNetwork(); service must not double-reset.
            assertEquals(0, resets)
            assertEquals("connected", prefs.getString(SingBoxVpnService.EXTRA_STATUS, null))
            assertEquals(connectedAt, prefs.getLong(SingBoxVpnService.EXTRA_CONNECTED_AT_MS, -1L))

            // Explicit resetNetwork forwards through NativeRuntime to the active service.
            NativeRuntime.worker.submit { NativeRuntime.resetNetwork() }.get(5, TimeUnit.SECONDS)
            shadowOf(Looper.getMainLooper()).idle()
            assertEquals(1, resets)

            val logMessages = sink.events.filter { it["type"] == "log" }.map { it["message"] }
            assertEquals(listOf("sleep", "wake", "network_reset"), logMessages)
        } finally {
            controller.destroy()
            NativeRuntime.worker.submit {}.get(5, TimeUnit.SECONDS)
            shadowOf(Looper.getMainLooper()).idle()
        }

        // Receiver is unregistered after destroy; further broadcasts must not fire hooks.
        shadowOf(pm).setIsDeviceIdleMode(true)
        shadowOf(Looper.getMainLooper()).idle()
        NativeRuntime.worker.submit {}.get(5, TimeUnit.SECONDS)
        shadowOf(pm).setIsDeviceIdleMode(false)
        shadowOf(Looper.getMainLooper()).idle()
        assertEquals(1, pauses)
        // Reset without an active service is a safe no-op.
        NativeRuntime.worker.submit { NativeRuntime.resetNetwork() }.get(5, TimeUnit.SECONDS)
        assertEquals(1, resets)
    }

    @Test
    fun runtimeStatePersistsAndBroadcastsOnStopRevokeDestroyAndCoreError() {
        val controller = Robolectric.buildService(SingBoxVpnService::class.java).create()
        val service = controller.get()
        val app = shadowOf(service.application)
        val expectedAction = "${service.packageName}${SingBoxVpnService.ACTION_VPN_STATE_CHANGED_SUFFIX}"
        val prefs = service.getSharedPreferences(SingBoxVpnService.RUNTIME_STATE_PREFS, Context.MODE_PRIVATE)
        val connectedAt = 1_700_000_123_456L

        try {
            val beforeStop = app.broadcastIntents.size
            service.publishRuntimeState("connecting", 0L, updatedAtMs = 100L)
            service.publishRuntimeState("connected", connectedAt, updatedAtMs = 200L)
            assertEquals("connected", prefs.getString(SingBoxVpnService.EXTRA_STATUS, null))
            assertEquals(connectedAt, prefs.getLong(SingBoxVpnService.EXTRA_CONNECTED_AT_MS, -1L))
            assertEquals(200L, prefs.getLong(SingBoxVpnService.EXTRA_UPDATED_AT_MS, -1L))

            // Notification "Disconnect" button delivers ACTION_STOP even when UI is gone.
            service.onStartCommand(Intent(service, SingBoxVpnService::class.java).setAction(SingBoxVpnService.ACTION_STOP), 0, 1)
            NativeRuntime.worker.submit {}.get(5, TimeUnit.SECONDS)
            shadowOf(Looper.getMainLooper()).idle()

            assertEquals("disconnected", prefs.getString(SingBoxVpnService.EXTRA_STATUS, null))
            assertEquals(0L, prefs.getLong(SingBoxVpnService.EXTRA_CONNECTED_AT_MS, -1L))
            assertTrue(prefs.getLong(SingBoxVpnService.EXTRA_UPDATED_AT_MS, 0L) > 0L)

            val broadcasts = app.broadcastIntents.drop(beforeStop).filter { it.action == expectedAction }
            assertEquals(listOf("connecting", "connected", "disconnecting", "disconnected"), broadcasts.map { it.getStringExtra(SingBoxVpnService.EXTRA_STATUS) })
            assertTrue(broadcasts.all { it.`package` == service.packageName })
            assertEquals(connectedAt, broadcasts[1].getLongExtra(SingBoxVpnService.EXTRA_CONNECTED_AT_MS, -1L))
            assertEquals(0L, broadcasts[3].getLongExtra(SingBoxVpnService.EXTRA_CONNECTED_AT_MS, -1L))
            assertTrue(broadcasts[3].getLongExtra(SingBoxVpnService.EXTRA_UPDATED_AT_MS, 0L) > 0L)
        } finally {
            controller.destroy()
            NativeRuntime.worker.submit {}.get(5, TimeUnit.SECONDS)
            shadowOf(Looper.getMainLooper()).idle()
        }

        // Verify onRevoke() also persists and broadcasts disconnected.
        val revokeController = Robolectric.buildService(SingBoxVpnService::class.java).create()
        val revokeService = revokeController.get()
        val revokeApp = shadowOf(revokeService.application)
        val revokePrefs = revokeService.getSharedPreferences(SingBoxVpnService.RUNTIME_STATE_PREFS, Context.MODE_PRIVATE)
        try {
            revokeService.publishRuntimeState("connected", connectedAt, updatedAtMs = 300L)
            val beforeRevoke = revokeApp.broadcastIntents.size
            revokeService.dispatchRevoke()
            NativeRuntime.worker.submit {}.get(5, TimeUnit.SECONDS)
            shadowOf(Looper.getMainLooper()).idle()

            assertEquals("disconnected", revokePrefs.getString(SingBoxVpnService.EXTRA_STATUS, null))
            assertEquals(0L, revokePrefs.getLong(SingBoxVpnService.EXTRA_CONNECTED_AT_MS, -1L))
            assertEquals("error", NativeRuntime.snapshot()["state"])
            val revokeBroadcasts = revokeApp.broadcastIntents.drop(beforeRevoke).filter { it.action == expectedAction }
            assertEquals(listOf("disconnecting", "disconnected"), revokeBroadcasts.map { it.getStringExtra(SingBoxVpnService.EXTRA_STATUS) })
            assertTrue(revokeBroadcasts.all { it.`package` == revokeService.packageName })
        } finally {
            revokeController.destroy()
            NativeRuntime.worker.submit {}.get(5, TimeUnit.SECONDS)
            shadowOf(Looper.getMainLooper()).idle()
        }

        // Verify core error shutdown also persists and broadcasts disconnected.
        val errorController = Robolectric.buildService(SingBoxVpnService::class.java).create()
        val errorService = errorController.get()
        val errorApp = shadowOf(errorService.application)
        val errorPrefs = errorService.getSharedPreferences(SingBoxVpnService.RUNTIME_STATE_PREFS, Context.MODE_PRIVATE)
        try {
            errorService.publishRuntimeState("connected", connectedAt, updatedAtMs = 350L)
            val beforeError = errorApp.broadcastIntents.size
            NativeRuntime.worker.submit { errorService.shutdownOnWorker("Core failed.") }.get(5, TimeUnit.SECONDS)
            shadowOf(Looper.getMainLooper()).idle()

            assertEquals("disconnected", errorPrefs.getString(SingBoxVpnService.EXTRA_STATUS, null))
            assertEquals(0L, errorPrefs.getLong(SingBoxVpnService.EXTRA_CONNECTED_AT_MS, -1L))
            assertEquals("error", NativeRuntime.snapshot()["state"])
            val errorBroadcasts = errorApp.broadcastIntents.drop(beforeError).filter { it.action == expectedAction }
            assertEquals(listOf("disconnecting", "disconnected"), errorBroadcasts.map { it.getStringExtra(SingBoxVpnService.EXTRA_STATUS) })
        } finally {
            errorController.destroy()
            NativeRuntime.worker.submit {}.get(5, TimeUnit.SECONDS)
            shadowOf(Looper.getMainLooper()).idle()
        }

        // Verify direct onDestroy() while connected also persists and broadcasts disconnected.
        val destroyController = Robolectric.buildService(SingBoxVpnService::class.java).create()
        val destroyService = destroyController.get()
        val destroyApp = shadowOf(destroyService.application)
        val destroyPrefs = destroyService.getSharedPreferences(SingBoxVpnService.RUNTIME_STATE_PREFS, Context.MODE_PRIVATE)
        destroyService.publishRuntimeState("connected", connectedAt, updatedAtMs = 400L)
        val beforeDestroy = destroyApp.broadcastIntents.size
        destroyController.destroy()
        NativeRuntime.worker.submit {}.get(5, TimeUnit.SECONDS)
        shadowOf(Looper.getMainLooper()).idle()

        assertEquals("disconnected", destroyPrefs.getString(SingBoxVpnService.EXTRA_STATUS, null))
        assertEquals(0L, destroyPrefs.getLong(SingBoxVpnService.EXTRA_CONNECTED_AT_MS, -1L))
        val destroyBroadcasts = destroyApp.broadcastIntents.drop(beforeDestroy).filter { it.action == expectedAction }
        assertEquals(listOf("disconnecting", "disconnected"), destroyBroadcasts.map { it.getStringExtra(SingBoxVpnService.EXTRA_STATUS) })
    }

    @Test
    fun publishLogWhitelistsSanitizedEventsWithoutOverwritingStatus() {
        NativeRuntime.publish("connected")
        val sink = RecordingSink()
        plugin.onListen(null, sink)
        shadowOf(Looper.getMainLooper()).idle()

        NativeRuntime.publishLog("info", "default_interface_changed")
        NativeRuntime.publishLog("info", "untrusted-secret-token=12345")
        NativeRuntime.publishLog("info", "network_paused")
        shadowOf(Looper.getMainLooper()).idle()

        assertEquals("connected", NativeRuntime.snapshot()["state"])
        val logs = sink.events.filter { it["type"] == "log" }.map { it["message"] }
        assertEquals(listOf("default_interface_changed", "network_paused"), logs)
    }

    @Test
    fun networkMonitorFallbackSelectsPhysicalCellularAndSkipsVpnOnWifiLoss() {
        val controller = Robolectric.buildService(SingBoxVpnService::class.java).create()
        try {
            val service = controller.get()
            val monitor = DefaultNetworkMonitor(service)
            val cm = monitor.connectivity
            val shadowCm = shadowOf(cm)

            val wifi = ShadowNetwork.newInstance(101)
            val cellular = ShadowNetwork.newInstance(102)
            val vpn = ShadowNetwork.newInstance(103)

            @Suppress("DEPRECATION")
            val wifiInfo = ShadowNetworkInfo.newInstance(
                NetworkInfo.DetailedState.CONNECTED,
                ConnectivityManager.TYPE_WIFI,
                0,
                true,
                NetworkInfo.State.CONNECTED,
            )
            @Suppress("DEPRECATION")
            val cellInfo = ShadowNetworkInfo.newInstance(
                NetworkInfo.DetailedState.CONNECTED,
                ConnectivityManager.TYPE_MOBILE,
                0,
                true,
                NetworkInfo.State.CONNECTED,
            )
            @Suppress("DEPRECATION")
            val vpnInfo = ShadowNetworkInfo.newInstance(
                NetworkInfo.DetailedState.CONNECTED,
                ConnectivityManager.TYPE_VPN,
                0,
                true,
                NetworkInfo.State.CONNECTED,
            )

            val wifiCaps = ShadowNetworkCapabilities.newInstance().also {
                shadowOf(it).addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                shadowOf(it).addCapability(NetworkCapabilities.NET_CAPABILITY_NOT_RESTRICTED)
                shadowOf(it).addCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN)
                shadowOf(it).addCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED)
                shadowOf(it).addCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)
            }
            val cellCaps = ShadowNetworkCapabilities.newInstance().also {
                shadowOf(it).addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                shadowOf(it).addCapability(NetworkCapabilities.NET_CAPABILITY_NOT_RESTRICTED)
                shadowOf(it).addCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN)
                shadowOf(it).addCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)
            }
            val vpnCaps = ShadowNetworkCapabilities.newInstance().also {
                shadowOf(it).addTransportType(NetworkCapabilities.TRANSPORT_VPN)
                shadowOf(it).removeCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN)
                shadowOf(it).addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
                shadowOf(it).addCapability(NetworkCapabilities.NET_CAPABILITY_NOT_RESTRICTED)
                shadowOf(it).addCapability(NetworkCapabilities.NET_CAPABILITY_VALIDATED)
            }
            assertFalse(vpnCaps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN))
            assertTrue(vpnCaps.hasTransport(NetworkCapabilities.TRANSPORT_VPN))

            shadowCm.clearAllNetworks()
            shadowCm.addNetwork(wifi, wifiInfo)
            shadowCm.addNetwork(cellular, cellInfo)
            shadowCm.addNetwork(vpn, vpnInfo)
            shadowCm.setNetworkCapabilities(wifi, wifiCaps)
            shadowCm.setNetworkCapabilities(cellular, cellCaps)
            shadowCm.setNetworkCapabilities(vpn, vpnCaps)

            // Losing Wi-Fi must immediately fall back to cellular instead of null.
            assertEquals(cellular, monitor.findFallbackNetwork(wifi))

            // Losing cellular when only VPN remains must fall back to null (never the VPN).
            shadowCm.removeNetwork(wifi)
            shadowCm.setNetworkCapabilities(wifi, null)
            assertNull(monitor.findFallbackNetwork(cellular))
        } finally {
            controller.destroy()
            NativeRuntime.worker.submit {}.get(5, TimeUnit.SECONDS)
        }
    }

    private class RecordingResult : MethodChannel.Result {
        var errorCode: String? = null
        var succeeded = false
        var notImplemented = false
        override fun success(result: Any?) { succeeded = true }
        override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) { this.errorCode = errorCode }
        override fun notImplemented() { notImplemented = true }
    }

    private class RecordingSink : EventChannel.EventSink {
        val events = mutableListOf<Map<*, *>>()
        override fun success(event: Any?) { events.add(event as Map<*, *>) }
        override fun error(code: String, message: String?, details: Any?) = Unit
        override fun endOfStream() = Unit
    }
}
