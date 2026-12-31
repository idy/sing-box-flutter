// SPDX-License-Identifier: GPL-3.0-or-later
package dev.idy.sing_box_flutter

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
    fun dozeBroadcastPausesOnIdleWakesAndResetsOnExitAndUnregistersOnDestroy() {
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

        val pm = service.getSystemService(PowerManager::class.java)
        try {
            // ShadowPowerManager.setIsDeviceIdleMode automatically broadcasts ACTION_DEVICE_IDLE_MODE_CHANGED.
            shadowOf(pm).setIsDeviceIdleMode(true)
            shadowOf(Looper.getMainLooper()).idle()
            NativeRuntime.worker.submit {}.get(5, TimeUnit.SECONDS)
            shadowOf(Looper.getMainLooper()).idle()
            assertEquals(1, pauses)
            assertEquals(0, wakes)
            assertEquals(0, resets)

            shadowOf(pm).setIsDeviceIdleMode(false)
            shadowOf(Looper.getMainLooper()).idle()
            NativeRuntime.worker.submit {}.get(5, TimeUnit.SECONDS)
            shadowOf(Looper.getMainLooper()).idle()
            assertEquals(1, pauses)
            assertEquals(1, wakes)
            assertEquals(1, resets)

            // Explicit resetNetwork forwards through NativeRuntime to the active service.
            NativeRuntime.worker.submit { NativeRuntime.resetNetwork() }.get(5, TimeUnit.SECONDS)
            shadowOf(Looper.getMainLooper()).idle()
            assertEquals(2, resets)

            val logMessages = sink.events.filter { it["type"] == "log" }.map { it["message"] }
            assertEquals(listOf("sleep", "wake", "network_reset", "network_reset"), logMessages)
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
        assertEquals(2, resets)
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
