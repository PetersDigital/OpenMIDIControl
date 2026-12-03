// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial
package com.petersdigital.openmidicontrol

import android.net.Network
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.os.Build
import androidx.annotation.RequiresApi
import java.net.Inet4Address
import java.util.concurrent.Executor

/** DNS-SD on a single Android Network. All state and callbacks live on the main thread. */
internal class NetworkMidi2Nsd(
    private val manager: NsdManager,
    private val executor: Executor,
    private val emit: (Map<String, Any?>) -> Unit,
) {
    data class Advertisement(
        val network: Network,
        val instance: String,
        val name: String,
        val productInstanceId: String,
        val port: Int,
        val request: Long,
    )

    private companion object {
        const val TYPE = "_midi2._udp"
    }

    private var discovery: Discovery? = null
    private var currentResolution: NsdManager.ResolveListener? = null
    private var desiredAdvertisement: Advertisement? = null
    private var registration: Registration? = null

    fun browse(network: Network) {
        if (discovery?.network == network) return
        stopBrowsing()
        val next = Discovery(network)
        discovery = next
        try {
            manager.discoverServices(TYPE, NsdManager.PROTOCOL_DNS_SD, network, executor, next)
        } catch (error: RuntimeException) {
            discovery = null
            failure("discovery", error.message)
        }
    }

    fun stopBrowsing() {
        val previous = discovery ?: return
        discovery = null
        previous.clear()
        runCatching { manager.stopServiceDiscovery(previous) }
        emit(mapOf("type" to "discovery", "active" to false))
    }

    private inner class Discovery(val network: Network) : NsdManager.DiscoveryListener {
        private val found = linkedMapOf<String, NsdServiceInfo>()
        private val callbacks = mutableMapOf<String, NsdManager.ServiceInfoCallback>()
        private val pending = linkedSetOf<String>()

        override fun onDiscoveryStarted(serviceType: String) {
            if (discovery === this) emit(mapOf("type" to "discovery", "active" to true))
        }

        override fun onDiscoveryStopped(serviceType: String) {
            if (discovery !== this) return
            discovery = null
            clear()
            emit(mapOf("type" to "discovery", "active" to false))
        }

        override fun onStartDiscoveryFailed(serviceType: String, errorCode: Int) {
            if (discovery !== this) return
            discovery = null
            clear()
            failure("discovery", errorCode.toString())
        }

        override fun onStopDiscoveryFailed(serviceType: String, errorCode: Int) {
            if (discovery === this) failure("discovery", errorCode.toString())
        }

        override fun onServiceFound(service: NsdServiceInfo) {
            if (discovery !== this) return
            val key = service.serviceName
            if (found.containsKey(key)) return
            found[key] = service
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                trackService(key, service)
            } else {
                pending.add(key)
                resolveNext()
            }
        }

        override fun onServiceLost(service: NsdServiceInfo) {
            if (discovery !== this) return
            val key = service.serviceName
            found.remove(key)
            pending.remove(key)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                callbacks.remove(key)?.let { unregisterCallback(it) }
            }
            peerLost(key)
        }

        @RequiresApi(Build.VERSION_CODES.UPSIDE_DOWN_CAKE)
        private fun trackService(key: String, service: NsdServiceInfo) {
            val callback = object : NsdManager.ServiceInfoCallback {
                override fun onServiceUpdated(info: NsdServiceInfo) {
                    if (discovery === this@Discovery && callbacks[key] === this) {
                        publishPeer(key, info)
                    }
                }

                override fun onServiceLost() {
                    if (discovery === this@Discovery && callbacks[key] === this) peerLost(key)
                }

                override fun onServiceInfoCallbackRegistrationFailed(errorCode: Int) {
                    if (callbacks[key] !== this) return
                    callbacks.remove(key)
                    found.remove(key)
                    if (discovery === this@Discovery) failure("resolve", errorCode.toString())
                }

                override fun onServiceInfoCallbackUnregistered() = Unit
            }
            callbacks[key] = callback
            try {
                manager.registerServiceInfoCallback(service, executor, callback)
            } catch (error: RuntimeException) {
                callbacks.remove(key)
                found.remove(key)
                failure("resolve", error.message)
            }
        }

        @RequiresApi(Build.VERSION_CODES.UPSIDE_DOWN_CAKE)
        private fun unregisterCallback(callback: NsdManager.ServiceInfoCallback) {
            runCatching { manager.unregisterServiceInfoCallback(callback) }
        }

        @Suppress("DEPRECATION")
        fun resolveNext() {
            if (discovery !== this || currentResolution != null) return
            while (pending.isNotEmpty()) {
                val key = pending.first()
                pending.remove(key)
                val original = found[key] ?: continue
                val listener = object : NsdManager.ResolveListener {
                    override fun onServiceResolved(service: NsdServiceInfo) {
                        if (discovery === this@Discovery && found[key] === original) {
                            publishPeer(key, service)
                        }
                        finish()
                    }

                    override fun onResolveFailed(service: NsdServiceInfo, errorCode: Int) {
                        if (discovery === this@Discovery && found[key] === original) {
                            found.remove(key)
                            failure("resolve", errorCode.toString())
                        }
                        finish()
                    }

                    private fun finish() {
                        if (currentResolution === this) currentResolution = null
                        discovery?.resolveNext()
                    }
                }
                currentResolution = listener
                try {
                    manager.resolveService(original, executor, listener)
                    return
                } catch (error: RuntimeException) {
                    currentResolution = null
                    failure("resolve", error.message)
                }
            }
        }

        fun clear() {
            found.clear()
            pending.clear()
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                callbacks.values.forEach { unregisterCallback(it) }
            }
            callbacks.clear()
            emit(mapOf("type" to "peersCleared"))
        }
    }

    @Suppress("DEPRECATION")
    private fun publishPeer(key: String, info: NsdServiceInfo) {
        if (info.port !in 1..65535) return
        val addresses = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            info.hostAddresses
        } else {
            listOfNotNull(info.host)
        }
        fun attribute(name: String) = info.attributes.entries
            .firstOrNull { it.key.equals(name, ignoreCase = true) }
            ?.value?.toString(Charsets.UTF_8)
        emit(
            mapOf(
                "type" to "peer",
                "key" to key,
                "name" to (attribute("UMPEndpointName") ?: key),
                "productInstanceId" to attribute("ProductInstanceId"),
                "addresses" to addresses.filterIsInstance<Inet4Address>().map { it.hostAddress },
                "port" to info.port,
            ),
        )
    }

    private fun peerLost(key: String) = emit(mapOf("type" to "peerLost", "key" to key))

    fun advertise(value: Advertisement?) {
        desiredAdvertisement = value
        reconcileRegistration()
    }

    private fun reconcileRegistration() {
        val current = registration
        val desired = desiredAdvertisement
        if (current != null) {
            if (current.value != desired && current.registered && !current.stopping) {
                current.stopping = true
                try {
                    manager.unregisterService(current)
                } catch (error: RuntimeException) {
                    current.stopping = false
                    failure("unregister", error.message, current.value.request)
                }
            }
            return
        }
        if (desired == null) return
        val listener = Registration(desired)
        registration = listener
        try {
            val info = NsdServiceInfo().apply {
                serviceType = TYPE
                serviceName = desired.instance
                port = desired.port
                network = desired.network
                setAttribute("UMPEndpointName", desired.name)
                setAttribute("ProductInstanceId", desired.productInstanceId)
            }
            manager.registerService(info, NsdManager.PROTOCOL_DNS_SD, executor, listener)
        } catch (error: RuntimeException) {
            registration = null
            desiredAdvertisement = null
            failure("advertise", error.message, desired.request)
        }
    }

    private inner class Registration(val value: Advertisement) : NsdManager.RegistrationListener {
        var registered = false
        var stopping = false

        override fun onServiceRegistered(info: NsdServiceInfo) {
            if (registration !== this) return
            registered = true
            if (desiredAdvertisement == value) {
                emit(mapOf("type" to "advertisement", "instance" to info.serviceName, "request" to value.request))
            } else {
                reconcileRegistration()
            }
        }

        override fun onRegistrationFailed(info: NsdServiceInfo, errorCode: Int) {
            if (registration !== this) return
            registration = null
            if (desiredAdvertisement == value) {
                desiredAdvertisement = null
                failure("advertise", errorCode.toString(), value.request)
            }
            reconcileRegistration()
        }

        override fun onServiceUnregistered(info: NsdServiceInfo) {
            if (registration !== this) return
            registration = null
            emit(mapOf("type" to "advertisement", "instance" to null, "request" to value.request))
            reconcileRegistration()
        }

        override fun onUnregistrationFailed(info: NsdServiceInfo, errorCode: Int) {
            if (registration !== this) return
            stopping = false
            failure("unregister", errorCode.toString(), value.request)
        }
    }

    private fun failure(operation: String, detail: String?, request: Long? = null) =
        emit(mapOf("type" to "error", "operation" to operation, "detail" to detail, "request" to request))
}
