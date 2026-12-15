// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial
package com.petersdigital.openmidicontrol

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.net.nsd.NsdManager
import android.net.wifi.WifiManager
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.net.Inet4Address
import java.net.UnknownHostException

/** Android owns LAN discovery and Wi-Fi policy. The Dart worker owns UDP MIDI. */
internal class NetworkMidi2AndroidBridge(
    context: Context,
    messenger: BinaryMessenger,
) : EventChannel.StreamHandler, MethodChannel.MethodCallHandler {
    private companion object {
        const val CHANNEL = "com.petersdigital.openmidicontrol/network_midi2"
    }

    private data class Lan(val network: Network, val address: String, val wifi: Boolean) {
        fun toMap() = mapOf(
            "id" to network.networkHandle,
            "address" to address,
            "wifi" to wifi,
        )
    }

    private val handler = Handler(Looper.getMainLooper())
    private val appContext = context.applicationContext
    private val power = context.getSystemService(PowerManager::class.java)
    private val connectivity = context.getSystemService(ConnectivityManager::class.java)
    private val wifiManager = context.getSystemService(WifiManager::class.java)
    private val methods = MethodChannel(messenger, CHANNEL)
    private val events = EventChannel(messenger, "${CHANNEL}_events")
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main)
    private var sink: EventChannel.EventSink? = null
    private val nsd = NetworkMidi2Nsd(
        context.getSystemService(NsdManager::class.java), context.mainExecutor, ::emit,
    )
    private val addresses = mutableMapOf<Network, String>()
    private val wifiNetworks = mutableMapOf<Network, Boolean>()
    private var lan: Lan? = null
    private var foreground = false
    private var background = false
    private var screenOff = false
    private var watching = false
    private var closed = false
    private var sessionNetwork: Long? = null
    private var wifiLock: WifiManager.WifiLock? = null
    private var lockFailed = false
    private var foregroundServiceStarted = false
    private var screenWakeLock: PowerManager.WakeLock? = null

    // How long a live session outlasts leaving the app; 0 releases it at once.
    private var keepAliveMs = 15 * 60_000L
    private var keptAlive = false
    private val releaseKeptAlive = Runnable { releaseBackgroundSession() }

    private val screenEvents = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            if (intent.action == Intent.ACTION_SCREEN_OFF) {
                retainScreenOffSession()
            } else if (intent.action == Intent.ACTION_USER_PRESENT) {
                // Give the activity time to resume when the keyguard is dismissed.
                handler.postDelayed({
                    if (screenOff && !foreground && power.isInteractive) onBackground()
                }, 500)
            }
        }
    }

    private val networks = object : ConnectivityManager.NetworkCallback() {
        override fun onCapabilitiesChanged(network: Network, capabilities: NetworkCapabilities) {
            when {
                capabilities.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) ->
                    wifiNetworks[network] = true
                capabilities.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) ->
                    wifiNetworks[network] = false
                else -> wifiNetworks.remove(network)
            }
            chooseLan()
        }

        override fun onLinkPropertiesChanged(network: Network, properties: LinkProperties) {
            val address = ipv4(properties)
            if (address == null) addresses.remove(network) else addresses[network] = address
            chooseLan()
        }

        override fun onLost(network: Network) {
            wifiNetworks.remove(network)
            addresses.remove(network)
            chooseLan()
        }
    }

    init {
        methods.setMethodCallHandler(this)
        events.setStreamHandler(this)
        appContext.registerReceiver(screenEvents, IntentFilter().apply {
            addAction(Intent.ACTION_SCREEN_OFF)
            addAction(Intent.ACTION_USER_PRESENT)
        }, Context.RECEIVER_NOT_EXPORTED)
    }

    fun setForeground(value: Boolean) {
        if (closed) return
        foreground = value
        if (!value && (!power.isInteractive || screenOff) && retainScreenOffSession()) return
        if (value) {
            handler.removeCallbacks(releaseKeptAlive)
            keptAlive = false
            background = false
            screenOff = false
            releaseScreenWakeLock()
            startSessionService()
        }
        applyWifiLock()
        emitLifecycle(if (value) "foreground" else "inactive")
    }

    fun onBackground() {
        if (closed) return
        foreground = false
        if (!power.isInteractive && retainScreenOffSession()) return
        background = true
        if (keptAlive || (keepAliveMs > 0 && sessionNetwork != null && foregroundServiceStarted)) {
            // Keep the service and socket so the DAW keeps this endpoint.
            if (!keptAlive) {
                keptAlive = true
                handler.postDelayed(releaseKeptAlive, keepAliveMs)
            }
            if (power.isInteractive) {
                screenOff = false
                releaseScreenWakeLock()
            }
            applyWifiLock()
            emitLifecycle("backgroundRetained")
            return
        }
        stopLanActivity()
        emitLifecycle("background")
    }

    private fun releaseBackgroundSession() {
        if (closed || !keptAlive) return
        keptAlive = false
        stopLanActivity()
        emitLifecycle("background")
    }

    private fun retainScreenOffSession(): Boolean {
        if (closed || (background && !keptAlive) || sessionNetwork == null || !foregroundServiceStarted) return false
        if (screenOff) return true
        screenWakeLock = power.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "OpenMIDIControl:NetworkMIDIScreenOff")
            .apply {
                setReferenceCounted(false)
                acquire()
            }
        screenOff = true
        applyWifiLock()
        emitLifecycle("screenOff")
        return true
    }

    private fun releaseScreenWakeLock() {
        screenWakeLock?.let { if (it.isHeld) it.release() }
        screenWakeLock = null
    }

    private fun startSessionService() {
        if (!foreground || sessionNetwork == null || foregroundServiceStarted) return
        try {
            val intent = Intent(appContext, NetworkMidi2ForegroundService::class.java)
                .setAction(NetworkMidi2ForegroundService.ACTION_START)
            appContext.startForegroundService(intent)
            foregroundServiceStarted = true
        } catch (error: RuntimeException) {
            emit(mapOf("type" to "error", "operation" to "sessionService", "detail" to error.message))
        }
    }

    private fun stopSessionService() {
        screenOff = false
        releaseScreenWakeLock()
        if (!foregroundServiceStarted) return
        foregroundServiceStarted = false
        try {
            val intent = Intent(appContext, NetworkMidi2ForegroundService::class.java)
                .setAction(NetworkMidi2ForegroundService.ACTION_STOP)
            appContext.startService(intent)
        } catch (_: RuntimeException) {
            // App may already be backgrounded/idle; onCreate() still promotes foreground before stopping if needed.
        }
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        if (closed) return
        sink = events
        emitLifecycle(when {
            keptAlive -> "backgroundRetained"
            background -> "background"
            screenOff -> "screenOff"
            foreground -> "foreground"
            else -> "inactive"
        })
        try {
            if (!watching) {
                val request = NetworkRequest.Builder()
                    .addTransportType(NetworkCapabilities.TRANSPORT_WIFI)
                    .addTransportType(NetworkCapabilities.TRANSPORT_ETHERNET)
                    .build()
                connectivity.registerNetworkCallback(request, networks, handler)
                watching = true
            }
            seedActiveNetwork()
            emit(mapOf("type" to "lan", "lan" to lan?.toMap()))
        } catch (error: RuntimeException) {
            emit(mapOf("type" to "error", "operation" to "network", "detail" to error.message))
        }
    }

    override fun onCancel(arguments: Any?) {
        sink = null
        stopLanActivity()
        if (watching) {
            runCatching { connectivity.unregisterNetworkCallback(networks) }
            watching = false
        }
        addresses.clear()
        wifiNetworks.clear()
        lan = null
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        try {
            when (call.method) {
                "getLan" -> {
                    if (lan == null) seedActiveNetwork()
                    result.success(lan?.toMap())
                }
                "startDiscovery" -> {
                    nsd.browse(requireLan(call).network)
                    result.success(null)
                }
                "stopDiscovery" -> {
                    nsd.stopBrowsing()
                    result.success(null)
                }
                "advertise" -> {
                    val selected = requireLan(call)
                    val instance = requireNotNull(call.argument<String>("instance"))
                    val name = requireNotNull(call.argument<String>("name"))
                    val product = requireNotNull(call.argument<String>("productInstanceId"))
                    val port = requireNotNull(call.argument<Number>("port")).toInt()
                    val request = requireNotNull(call.argument<Number>("request")).toLong()
                    require(port in 1..65535) { "Invalid UDP port" }
                    nsd.advertise(NetworkMidi2Nsd.Advertisement(selected.network, instance, name, product, port, request))
                    result.success(null)
                }
                "stopAdvertising" -> {
                    nsd.advertise(null)
                    result.success(null)
                }
                "resolveHost" -> resolveHost(requireLan(call), requireNotNull(call.argument<String>("host")), result)
                "setBackgroundKeepAlive" -> {
                    val minutes = call.argument<Number>("minutes")?.toLong() ?: 0L
                    keepAliveMs = minutes.coerceIn(0L, 24 * 60L) * 60_000L
                    result.success(null)
                }
                "setSessionActive" -> {
                    sessionNetwork = if (call.argument<Boolean>("active") == true) {
                        val network = call.argument<Number>("networkId")?.toLong()
                        network?.takeIf { it == lan?.network?.networkHandle && (!background || keptAlive) }
                    } else {
                        null
                    }
                    if (sessionNetwork == null) lockFailed = false
                    if (sessionNetwork == null) stopSessionService() else startSessionService()
                    applyWifiLock()
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        } catch (error: SecurityException) {
            result.error("network_permission", error.message, null)
        } catch (error: RuntimeException) {
            result.error("network_unavailable", error.message, null)
        }
    }

    private fun requireLan(call: MethodCall): Lan {
        val selected = lan
        check(!background && selected != null &&
            selected.network.networkHandle == call.argument<Number>("networkId")?.toLong()) {
            "The selected IPv4 LAN is unavailable"
        }
        return selected
    }

    private fun resolveHost(selected: Lan, host: String, result: MethodChannel.Result) {
        scope.launch {
            try {
                val address = withContext(Dispatchers.IO) {
                    selected.network.getAllByName(host)
                        .firstOrNull { it is Inet4Address }?.hostAddress
                }
                when {
                    selected != lan || background -> result.error("network_unavailable", "The LAN changed", null)
                    address == null -> result.error("ipv4_required", "The host has no IPv4 address", null)
                    else -> result.success(address)
                }
            } catch (error: UnknownHostException) {
                result.error("host_not_found", error.message, null)
            } catch (error: SecurityException) {
                result.error("network_permission", error.message, null)
            }
        }
    }

    private fun ipv4(properties: LinkProperties?): String? = properties?.linkAddresses
        ?.map { it.address }
        ?.firstOrNull { it is Inet4Address && !it.isLoopbackAddress && !it.isAnyLocalAddress }
        ?.hostAddress

    private fun seedActiveNetwork() {
        val active = connectivity.activeNetwork ?: return
        val capabilities = connectivity.getNetworkCapabilities(active) ?: return
        val properties = connectivity.getLinkProperties(active) ?: return
        networks.onCapabilitiesChanged(active, capabilities)
        networks.onLinkPropertiesChanged(active, properties)
    }

    private fun chooseLan() {
        if (closed || sink == null) return
        val active = connectivity.activeNetwork
        val network = active?.takeIf { it in addresses && it in wifiNetworks }
            ?: lan?.network?.takeIf { it in addresses && it in wifiNetworks }
            ?: wifiNetworks.keys.firstOrNull { wifiNetworks[it] == true && it in addresses }
            ?: wifiNetworks.keys.firstOrNull { it in addresses }
        val next = network?.let { Lan(it, addresses.getValue(it), wifiNetworks.getValue(it)) }
        if (lan == next) return
        stopLanActivity()
        lan = next
        emit(mapOf("type" to "lan", "lan" to next?.toMap()))
    }

    private fun applyWifiLock() {
        val selected = lan
        val shouldHold = foreground && !screenOff && selected?.wifi == true &&
            selected.network.networkHandle == sessionNetwork
        if (!shouldHold) {
            val held = wifiLock
            wifiLock = null
            if (held?.isHeld == true) runCatching { held.release() }
            return
        }
        if (wifiLock?.isHeld == true || lockFailed) return
        try {
            wifiLock = wifiManager.createWifiLock(WifiManager.WIFI_MODE_FULL_LOW_LATENCY, "OpenMIDIControl:NetworkMIDI2")
                .apply {
                    setReferenceCounted(false)
                    acquire()
                }
        } catch (error: RuntimeException) {
            lockFailed = true
            emit(mapOf("type" to "error", "operation" to "wifiLock", "detail" to error.message))
        }
    }

    private fun stopLanActivity() {
        sessionNetwork = null
        stopSessionService()
        applyWifiLock()
        lockFailed = false
        nsd.stopBrowsing()
        nsd.advertise(null)
    }

    private fun emit(value: Map<String, Any?>) {
        if (!closed) sink?.success(value)
    }

    private fun emitLifecycle(state: String) = emit(mapOf("type" to "lifecycle", "state" to state))

    fun close() {
        if (closed) return
        closed = true
        handler.removeCallbacks(releaseKeptAlive)
        appContext.unregisterReceiver(screenEvents)
        onCancel(null)
        methods.setMethodCallHandler(null)
        events.setStreamHandler(null)
        scope.cancel()
    }
}
