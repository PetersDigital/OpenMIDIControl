// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial
package com.petersdigital.openmidicontrol
 
import com.petersdigital.openmidicontrol.BuildConfig

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.hardware.usb.UsbManager
import android.media.midi.MidiDevice
import android.media.midi.MidiDeviceInfo
import android.media.midi.MidiInputPort
import android.media.midi.MidiManager
import android.content.ComponentName
import android.content.pm.PackageManager
import android.media.midi.MidiOutputPort
import android.media.midi.MidiReceiver
import android.util.Log
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.os.VibrationEffect
import android.os.Vibrator
import android.os.VibratorManager
import androidx.core.content.ContextCompat
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import kotlinx.coroutines.*
import kotlinx.coroutines.channels.Channel
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicBoolean

class MainActivity : FlutterActivity() {
    companion object {
        var activeInstance: MainActivity? = null
        
        // Pre-allocated static events to reduce GC pressure
        private val EVENT_USB_AVAILABLE = mapOf("type" to "usb_state", "state" to "AVAILABLE")
        private val EVENT_USB_DISCONNECTED = mapOf("type" to "usb_state", "state" to "DISCONNECTED")
        private val EVENT_USB_CONNECTED = mapOf("type" to "usb_state", "state" to "CONNECTED")
    }

    private val mainScope = CoroutineScope(Dispatchers.Main + Job())

    private val CHANNEL = "com.petersdigital.openmidicontrol/midi"
    private val EVENTS_CHANNEL = "com.petersdigital.openmidicontrol/midi_events"
    private val SYSTEM_EVENT_CHANNEL = "com.petersdigital.openmidicontrol/system_events"
    private var midiManager: MidiManager? = null

    // Abstracted Host and Peripheral Backends
    private var hostMidiBackend: NativeAndroidMidiBackend? = null
    private class HuiSelection(val generation: Long?) {
        fun matches(routeGeneration: Long?) =
            routeGeneration != null && (generation == null || generation == routeGeneration)
    }

    @Volatile private var huiSelection: HuiSelection? = null
    private var peripheralMidiBackend: MidiPortBackend? = null

    private var eventSink: EventChannel.EventSink? = null
    private var systemEventSink: EventChannel.EventSink? = null
    private val deviceCallbacks = mutableListOf<MidiManager.DeviceCallback>()

    private val mainThreadHandler = Handler(Looper.getMainLooper())
    private var currentUsbMode = "peripheral" // Default to peripheral as per AGENTS.md priorities

    private var cachedDevicesList: List<Map<String, Any>>? = null

    // Rate-limiting and Deduplication state
    private val suppressionWindowNs = 75_000_000L // 75ms
    private val rateLimitNs = 8_333_333L // ~120Hz (8.3ms)
    private val sendHistory = MidiSendHistory(suppressionWindowNs, rateLimitNs)
    private val lastSentTime = sendHistory.lastSentTime

    // Thread Separation: Multiplexer channel for incoming MIDI event batches.
    private val eventMultiplexer = Channel<LongArray>(capacity = Channel.UNLIMITED)
    private val emptyBuffers = Channel<LongArray>(capacity = 8)
    private val nextPortGeneration = java.util.concurrent.atomic.AtomicLong()
    private var useMidiBatchV2 = false
    @Volatile private var controlBridge: Channel<IncomingControlFrame>? = null
    private var controlDispatchJob: Job? = null
    private val incomingPeripheralUmpChannel = Channel<Long>(capacity = Channel.UNLIMITED)

    private sealed interface IncomingControlFrame {
        val generation: Long
        val sequence: Long
        val timestampNs: Long
    }

    private class IncomingSysEx7(
        override val generation: Long,
        override val sequence: Long,
        val group: Int,
        override val timestampNs: Long,
        val payload: ByteArray,
    ) : IncomingControlFrame

    private class IncomingUmpStream(
        override val generation: Long,
        override val sequence: Long,
        override val timestampNs: Long,
        val words: IntArray,
    ) : IncomingControlFrame

    // Per-port sharded processing session state
    private class ActivePortSession(
        val generation: Long,
        val buffer: MidiParser.IncomingEventsBuffer,
        val job: Job
    )

    // Manage active sessions for hardware, virtual, and peripheral backends.
    private val activeSessions = ConcurrentHashMap<String, ActivePortSession>()
 
    init {
        repeat(8) { emptyBuffers.trySend(LongArray(3003)) }
    }

    private var batchDispatchJob: Job? = null
    private val batchDispatchRunnable: suspend CoroutineScope.() -> Unit = {
        // Consumer coroutine: processes batches produced by sharded parsing coroutines
        for (payload in eventMultiplexer) {
            try {
                val count = payload[2].toInt()
                if (count > 0) {
                    withContext(Dispatchers.Main.immediate) {
                        if (activeSessions.values.any { it.generation == payload[1] }) {
                            val sink = eventSink
                            if (sink != null) {
                                if (useMidiBatchV2) {
                                    sink.success(payload.copyOf(3 + count * 3))
                                } else {
                                    val legacy = toLegacyMidiBatch(payload, count)
                                    if (legacy[0] > 0) sink.success(legacy)
                                }
                            }
                        }
                    }
                }
            } finally {
                val result = emptyBuffers.trySend(payload)
                if (result.isFailure) {
                    android.util.Log.e("MainActivity", "Failed to return buffer to pool: ${result.exceptionOrNull()}")
                }
            }
        }
    }
    private fun toLegacyMidiBatch(payload: LongArray, count: Int): LongArray {
        val legacy = LongArray(1 + count * 2)
        var writeIndex = 1
        for (i in 3 until 3 + count * 3 step 3) {
            val word0 = payload[i]
            if (word0 ushr 28 != 0x2L) continue
            legacy[writeIndex++] = word0
            legacy[writeIndex++] = (payload[i + 2] / 1_000_000L) and 0xFFFFFFFFL
        }
        legacy[0] = (writeIndex - 1).toLong()
        return if (writeIndex == legacy.size) legacy else legacy.copyOf(writeIndex)
    }

    private val coroutineScope = CoroutineScope(Dispatchers.Default + SupervisorJob())

    private var lastUsbStateIsConnected = false
    private var lastUsbHostConnectedState = false
    private var lastUsbBroadcastKey: String? = null
    private var lastUsbBroadcastMs = 0L
    private val duplicateUsbBroadcastWindowMs = 1000L
    private var lastDeviceEventKey: String? = null
    private var lastDeviceEventMs = 0L
    private val duplicateDeviceEventWindowMs = 1000L
    private val legacyMsgBuffer = ByteArray(3)
    private val umpMsgBuffer = ByteArray(4)
    private val midi2MsgBuffer = ByteArray(8)

    private fun shouldSuppressDuplicateDeviceEvent(type: String, id: String): Boolean {
        val nowMs = SystemClock.elapsedRealtime()
        val key = "$type:$id"
        val suppress = key == lastDeviceEventKey && (nowMs - lastDeviceEventMs) < duplicateDeviceEventWindowMs

        lastDeviceEventKey = key
        lastDeviceEventMs = nowMs
        return suppress
    }



    private fun shouldSuppressDuplicateUsbBroadcast(
        connected: Boolean,
        configured: Boolean,
        midi: Boolean
    ): Boolean {
        val nowMs = SystemClock.elapsedRealtime()
        val key = "$connected:$configured:$midi"
        val suppress = key == lastUsbBroadcastKey && (nowMs - lastUsbBroadcastMs) < duplicateUsbBroadcastWindowMs

        lastUsbBroadcastKey = key
        lastUsbBroadcastMs = nowMs
        return suppress
    }

    private val usbStateReceiver = object : BroadcastReceiver() {
        override fun onReceive(context: Context, intent: Intent) {
            if (intent.action == "android.hardware.usb.action.USB_STATE") {
                val connected = intent.extras?.getBoolean("connected") ?: false
                val configured = intent.extras?.getBoolean("configured") ?: false
                val midi = intent.extras?.getBoolean("midi") ?: false
                val isMidiActive = intent.getBooleanExtra("midi_active", false)

                if (!connected || !isMidiActive) {
                    MidiSystemManager.setUsbHostConnected(false)
                }

                if (shouldSuppressDuplicateUsbBroadcast(connected, configured, midi)) {
                    return
                }

                val isMidiConnected = connected && configured && midi

                if (isMidiConnected) {
                    cachedDevicesList = null // Invalidate cache on USB state transition
                    if (!lastUsbStateIsConnected) {
                        lastUsbStateIsConnected = true
                        mainThreadHandler.post {
                            systemEventSink?.success(EVENT_USB_AVAILABLE)
                        }
                    }
                } else if (!connected) {
                    cachedDevicesList = null // Invalidate cache on USB state transition
                    if (lastUsbStateIsConnected) {
                        lastUsbStateIsConnected = false
                        mainThreadHandler.post {
                            systemEventSink?.success(EVENT_USB_DISCONNECTED)
                        }
                    }
                }
            }
        }
    }

    private fun isUsbPeripheral(deviceInfo: MidiDeviceInfo): Boolean {
        val properties = deviceInfo.properties
        val product = properties.getString(MidiDeviceInfo.PROPERTY_PRODUCT) ?: ""
        val name = properties.getString(MidiDeviceInfo.PROPERTY_NAME) ?: ""
        val isUsbType = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
            deviceInfo.type == MidiDeviceInfo.TYPE_USB
        } else {
            false
        }

        // We check if it is explicitly a USB peripheral port.
        return (product.contains("USB Peripheral Port", ignoreCase = true) ||
                name.contains("USB Peripheral Port", ignoreCase = true) ||
                name.contains("Android USB Peripheral", ignoreCase = true) ||
                product.contains("Android USB Peripheral", ignoreCase = true) ||
                (isUsbType && name.contains("OpenMIDIControl", ignoreCase = true))) &&
                deviceInfo.inputPortCount > 0 && deviceInfo.outputPortCount > 0
    }

    private data class AvailableMidiDevice(val info: MidiDeviceInfo, val isUmp: Boolean)

    private fun getAvailableMidiDevices(): Collection<AvailableMidiDevice> {
        val manager = midiManager ?: return emptyList()
        val merged = LinkedHashMap<Int, AvailableMidiDevice>()
        manager.getDevicesForTransport(MidiManager.TRANSPORT_UNIVERSAL_MIDI_PACKETS).forEach { device ->
            merged[device.id] = AvailableMidiDevice(device, isUmp = true)
        }
        manager.getDevicesForTransport(MidiManager.TRANSPORT_MIDI_BYTE_STREAM).forEach { device ->
            merged[device.id] = AvailableMidiDevice(device, isUmp = false)
        }
        return merged.values
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        activeInstance = this
        
        // Ensure we don't leak instances or keep stale callbacks on engine re-attachment
        teardownMidiDeviceCallback()

        // Subscribe to persistent MIDI events from the system manager.
        // This ensures events are captured even when the Activity is in the background or between focus shifts.
        coroutineScope.launch {
            MidiSystemManager.incomingEvents.collect { packedLong ->
                incomingPeripheralUmpChannel.send(packedLong)
            }
        }

        coroutineScope.launch {
            for (packedLong in incomingPeripheralUmpChannel) {
                val ump = (packedLong ushr 32).toInt()
                val timestamp = packedLong and 0xFFFFFFFFL
                handleIncomingPeripheralUmp(ump, timestamp)
            }
        }

        coroutineScope.launch(Dispatchers.Main) {
            MidiSystemManager.usbHostConnected.collect { connected ->
                if (connected) {
                    sendSystemEvent("usb_state", EVENT_USB_CONNECTED)
                }
            }
        }

        coroutineScope.launch(Dispatchers.Main) {
            MidiSystemManager.portFailures.collect { portId ->
                handlePortFailure(portId)
            }
        }

        midiManager = getSystemService(Context.MIDI_SERVICE) as MidiManager?

        val filter = IntentFilter("android.hardware.usb.action.USB_STATE")
        val stickyIntent = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            registerReceiver(usbStateReceiver, filter, Context.RECEIVER_NOT_EXPORTED)
        } else {
            registerReceiver(usbStateReceiver, filter)
        }

        EventChannel(flutterEngine.dartExecutor.binaryMessenger, EVENTS_CHANNEL).setStreamHandler(
            object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                    useMidiBatchV2 = arguments == 2 || arguments == 3
                    eventSink = events
                    stopControlDispatch()
                    if (arguments == 3 && events != null) {
                        startControlDispatch(events)
                    }
                    startBatchDispatchTimer()
                }

                override fun onCancel(arguments: Any?) {
                    eventSink = null
                    stopControlDispatch()
                    stopBatchDispatchTimer()
                }
            }
        )

        EventChannel(flutterEngine.dartExecutor.binaryMessenger, SYSTEM_EVENT_CHANNEL).setStreamHandler(
            object : EventChannel.StreamHandler {
                override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
                    systemEventSink = events

                    // Stagger initialization to avoid CPU spike on app launch
                    mainThreadHandler.postDelayed({
                        if (systemEventSink != null) {
                            setupMidiDeviceCallback()

                            // Evaluate the initial sticky intent if available
                            stickyIntent?.let {
                                val connected = it.extras?.getBoolean("connected") ?: false
                                val configured = it.extras?.getBoolean("configured") ?: false
                                val midi = it.extras?.getBoolean("midi") ?: false
                                val isMidiConnected = connected && configured && midi

                                if (isMidiConnected) {
                                    lastUsbStateIsConnected = true
                                    lastUsbHostConnectedState = false
                                    systemEventSink?.success(EVENT_USB_AVAILABLE)
                                } else if (!connected) {
                                    lastUsbStateIsConnected = false
                                    cachedDevicesList = null
                                    systemEventSink?.success(EVENT_USB_DISCONNECTED)
                                }
                            }
                        }
                    }, 500L)
                }

                override fun onCancel(arguments: Any?) {
                    systemEventSink = null
                    teardownMidiDeviceCallback()
                }
            }
        )

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "setUsbMode" -> {
                    val mode = call.argument<String>("mode")
                    if (mode != null) {
                        currentUsbMode = mode
                        if (mode == "peripheral") {
                            // Reset host connection state to force a new heartbeat handshake
                            MidiSystemManager.setUsbHostConnected(false)
                        }
                        result.success(true)
                    } else {
                        result.error("INVALID_ARGUMENT", "Mode is required", null)
                    }
                }
                "resetMidiTransport" -> {
                    sendHistory.clear()
                    Log.i("MainActivity", "MIDI Transport state reset (deduplication buffers cleared)")
                    result.success(true)
                }
                "getMidiDevices" -> {
                    result.success(getMidiDevices())
                }
                "isMidiSupported" -> {
                    val supported = context.packageManager.hasSystemFeature("android.software.midi")
                    result.success(supported)
                }
                "connectToDevice" -> {
                    val id = call.argument<String>("id")
                    val inputPort = call.argument<Int>("inputPort")
                    val outputPort = call.argument<Int>("outputPort")
                    if (id != null) {
                        connectToDevice(id, inputPort, outputPort, result)
                    } else {
                        result.error("INVALID_ARGUMENT", "Device ID is required", null)
                    }
                }
                "disconnectDevice" -> {
                    disconnectDevice()
                    result.success(null)
                }
                "moveToBackground" -> {
                    result.success(moveTaskToBack(true))
                }
                "sendMidiCC" -> {
                    val cc = call.argument<Int>("cc")
                    val value = call.argument<Int>("value")
                    val isFinal = call.argument<Boolean>("isFinal") ?: false

                    if (cc != null && value != null) {
                        if (cc !in 0..127 || value !in 0..127) {
                            result.error("INVALID_ARGUMENT", "CC and value must be in the range 0..127", null)
                        } else {
                            try {
                                val safeCc = cc and 0x7F
                                val safeValue = value and 0x7F
                                val umpInt = ((0x2 and 0x0F) shl 28) or 
                                             ((0x0 and 0x0F) shl 24) or 
                                             ((0xB0 and 0xFF) shl 16) or 
                                             (safeCc shl 8) or 
                                             safeValue
                                processMidiEvent(umpInt, isFinal, System.nanoTime())
                                result.success(true)
                            } catch (e: Exception) {
                                result.error("SEND_FAILED", "Failed to send MIDI CC: ${e.message}", null)
                            }
                        }
                    } else {
                        result.error("INVALID_ARGUMENT", "CC and value are required", null)
                    }
                }
                "sendMidiCCBatch" -> {
                    val events = call.argument<LongArray>("events")
                    if (events != null) {
                        try {
                            withUsbCcBatch { batch ->
                                for (i in 0 until events.size step 2) {
                                    val umpInt = events[i].toInt()
                                    val flags = events[i + 1]
                                    val isFinal = (flags and 1L) != 0L
                                    val acceptFeedback = (flags and 2L) != 0L
                                    processMidiEvent(
                                        umpInt, isFinal, System.nanoTime(), acceptFeedback, usbCcBatch = batch
                                    )
                                }
                            }
                            result.success(true)
                        } catch (e: Exception) {
                            result.error("BATCH_SEND_FAILED", "Failed to send MIDI batch: ${e.message}", null)
                        }
                    } else {
                        result.error("INVALID_ARGUMENT", "Events batch is required", null)
                    }
                }
                "setHuiHeartbeatEnabled" -> {
                    val enabled = call.argument<Boolean>("enabled") == true
                    val requested = call.argument<Number>("generation")?.toLong()
                    val host = hostMidiBackend
                    if (enabled && requested != null &&
                        (host?.inputPort == null || host.outputPort == null ||
                            activeSessions[host.portId]?.generation != requested)
                    ) {
                        result.success(false)
                    } else {
                        if (!enabled) {
                            if (requested == null || huiSelection?.generation == requested) {
                                huiSelection = null
                            }
                        } else if (huiSelection == null || huiSelection?.generation != requested) {
                            huiSelection = HuiSelection(requested)
                        }
                        result.success(true)
                    }
                }
                "getSurfaceDetectionRoute" -> {
                    val host = hostMidiBackend
                    val generation = host?.portId?.let(activeSessions::get)?.generation
                    result.success(
                        if (host?.inputPort != null && host.outputPort != null && generation != null) {
                            mapOf("generation" to generation, "supportsMcu" to !host.supportsMidi2)
                        } else null
                    )
                }
                "getHuiRouteGeneration" -> {
                    val host = hostMidiBackend
                    val generation = host?.portId?.let(activeSessions::get)?.generation
                    result.success(if (host?.inputPort != null && host.outputPort != null &&
                        huiSelection?.matches(generation) == true) generation else null)
                }
                "tapHuiHeader" -> {
                    val host = hostMidiBackend
                    val generation = call.argument<Number>("generation")?.toLong()
                    val zone = call.argument<Int>("zone")
                    val port = call.argument<Int>("port")
                    if (huiSelection?.matches(generation) != true || host?.inputPort == null || host.outputPort == null ||
                        generation == null || activeSessions[host.portId]?.generation != generation
                    ) {
                        result.error("HUI_ROUTE_CHANGED", "The selected HUI route is unavailable", null)
                    } else {
                        val message = if (zone != null && port != null) HuiHeader.encodeTap(zone, port, host.isUmp) else null
                        if (message == null) {
                            result.error("INVALID_ARGUMENT", "Invalid HUI header address", null)
                        } else {
                            result.success(host.trySend(message, 0, message.size, System.nanoTime()))
                        }
                    }
                }
                "sendHuiFaderTouch" -> {
                    val host = hostMidiBackend
                    val generation = call.argument<Number>("generation")?.toLong()
                    val strip = call.argument<Int>("strip")
                    val touched = call.argument<Boolean>("touched")
                    if (huiSelection?.matches(generation) != true || host?.inputPort == null || host.outputPort == null ||
                        generation == null || activeSessions[host.portId]?.generation != generation
                    ) {
                        result.error("HUI_ROUTE_CHANGED", "The selected HUI route is unavailable", null)
                    } else {
                        val message = if (strip != null && touched != null) {
                            HuiHeader.encodeFaderTouch(strip, touched, host.isUmp)
                        } else null
                        if (message == null) {
                            result.error("INVALID_ARGUMENT", "Invalid HUI fader touch", null)
                        } else {
                            result.success(host.trySend(message, 0, message.size, System.nanoTime()))
                        }
                    }
                }
                "sendHuiFaderMove" -> {
                    val host = hostMidiBackend
                    val generation = call.argument<Number>("generation")?.toLong()
                    val strip = call.argument<Int>("strip")
                    val value = call.argument<Int>("value")
                    if (huiSelection?.matches(generation) != true || host?.inputPort == null || host.outputPort == null ||
                        generation == null || activeSessions[host.portId]?.generation != generation
                    ) {
                        result.error("HUI_ROUTE_CHANGED", "The selected HUI route is unavailable", null)
                    } else {
                        val message = if (strip != null && value != null) {
                            HuiHeader.encodeFaderMove(strip, value, host.isUmp)
                        } else null
                        if (message == null) {
                            result.error("INVALID_ARGUMENT", "Invalid HUI fader move", null)
                        } else {
                            result.success(host.trySend(message, 0, message.size, System.nanoTime()))
                        }
                    }
                }
                "getMidiOutputGeneration" -> {
                    val host = hostMidiBackend
                    result.success(if (host?.inputPort != null) activeSessions[host.portId]?.generation else null)
                }
                "getUmpStreamRouteGeneration" -> {
                    val host = hostMidiBackend
                    result.success(
                        if (host != null && host.isUmp && host.inputPort != null && host.outputPort != null)
                            activeSessions[host.portId]?.generation else null
                    )
                }
                "getMidiRouteStatus" -> {
                    val host = hostMidiBackend
                    val generation = host?.portId?.let(activeSessions::get)?.generation
                    result.success(if (host == null || generation == null) null else mapOf(
                        "generation" to generation,
                        "transport" to when {
                            isUsbPeripheral(host.device.info) -> "USB peripheral"
                            host.device.info.type == MidiDeviceInfo.TYPE_USB -> "USB host"
                            host.device.info.type == MidiDeviceInfo.TYPE_BLUETOOTH -> "Bluetooth"
                            else -> "Virtual MIDI"
                        },
                        "isUmp" to host.isUmp,
                        "midi2" to host.supportsMidi2,
                        "bidirectional" to (host.inputPort != null && host.outputPort != null),
                        "canConfigure" to (host.device.info.type == MidiDeviceInfo.TYPE_VIRTUAL),
                    ))
                }
                "sendUmpStream" -> {
                    val generation = call.argument<Number>("generation")?.toLong()
                    val packet = call.argument<ByteArray>("packet")
                    val host = hostMidiBackend
                    if (generation == null || host == null || !host.isUmp ||
                        host.inputPort == null || host.outputPort == null ||
                        activeSessions[host.portId]?.generation != generation
                    ) {
                        result.error("MIDI_ROUTE_CHANGED", "The bidirectional UMP route is unavailable", null)
                    } else if (packet == null || packet.size != 16 || (packet[0].toInt() and 0xf0) != 0xf0) {
                        result.error("INVALID_ARGUMENT", "Expected one 128-bit UMP Stream packet", null)
                    } else if (host.trySend(packet, 0, packet.size, System.nanoTime())) {
                        result.success(true)
                    } else {
                        result.error("UMP_STREAM_SEND_FAILED", "The MIDI output did not accept the packet", null)
                    }
                }
                "sendSysEx7" -> {
                    val generation = call.argument<Number>("generation")?.toLong()
                    val group = call.argument<Number>("group")?.toLong()
                    val payload = call.argument<ByteArray>("payload")
                    val host = hostMidiBackend
                    val port = host?.inputPort
                    if (generation == null || host == null || port == null ||
                        activeSessions[host.portId]?.generation != generation
                    ) {
                        result.error("MIDI_ROUTE_CHANGED", "The selected MIDI output is unavailable", null)
                    } else if (group == null || group !in 0L..15L || payload == null) {
                        result.error("INVALID_ARGUMENT", "Invalid SysEx7 group or payload", null)
                    } else {
                        val message = SysEx7Encoder.encode(payload, group.toInt(), host.isUmp)
                        if (message == null) {
                            result.error("INVALID_ARGUMENT", "Invalid SysEx7 payload for this transport", null)
                        } else if (message.size > port.maxMessageSize) {
                            result.error("SYSEX7_PORT_LIMIT", "SysEx7 frame exceeds the port write limit", null)
                        } else if (host.trySend(message, 0, message.size, System.nanoTime())) {
                            result.success(true)
                        } else {
                            result.error("SYSEX7_SEND_FAILED", "The MIDI output did not accept the frame", null)
                        }
                    }
                }
                "getMcuRouteGeneration" -> {
                    val host = hostMidiBackend
                    val group = call.argument<Int>("group") ?: 0
                    result.success(
                        if (host != null && host.inputPort != null &&
                            host.outputPort != null && !host.supportsMidi2 &&
                            group in 0..15 && (host.isUmp || group == 0)
                        ) activeSessions[host.portId]?.generation else null
                    )
                }
                "sendMcuBatch" -> {
                    val generation = call.argument<Number>("generation")?.toLong()
                    val events = call.argument<LongArray>("events")
                    val host = hostMidiBackend
                    if (generation == null || host == null || host.supportsMidi2 ||
                        activeSessions[host.portId]?.generation != generation
                    ) {
                        result.error("MCU_ROUTE_CHANGED", "The selected MCU port is unavailable", null)
                    } else if (events == null || !isValidMcuBatch(events, host.isUmp)) {
                        result.error("INVALID_ARGUMENT", "Invalid MCU voice batch", null)
                    } else {
                        sendMcuBatch(host, events)
                        result.success(true)
                    }
                }
                "sendMidiBatchV2" -> {
                    val events = call.argument<LongArray>("events")
                    if (events == null || !isValidMidi2Batch(events)) {
                        result.error("INVALID_ARGUMENT", "Invalid versioned MIDI batch", null)
                    } else {
                        withUsbCcBatch { batch ->
                            for (i in 1 until events.size step 3) {
                                val word0 = events[i].toInt()
                                val word1 = events[i + 1].toInt()
                                val flags = events[i + 2]
                                val isFinal = (flags and 1L) != 0L
                                val acceptFeedback = (flags and 2L) != 0L
                                val nowNs = System.nanoTime()
                                if (word0 ushr 28 == 4) {
                                    processMidi2Controller(word0, word1, isFinal, nowNs, acceptFeedback, batch)
                                } else {
                                    processMidiEvent(word0, isFinal, nowNs, acceptFeedback, usbCcBatch = batch)
                                }
                            }
                        }
                        result.success(true)
                    }
                }
                "vibrate" -> {
                    val patternRaw = call.argument<List<*>>("pattern")
                    val amplitudeRaw = call.argument<List<*>>("amplitude")

                    if (patternRaw != null && amplitudeRaw != null) {
                        // SECURITY: Validate bounds of vibration pattern arrays to prevent native crash
                        if (patternRaw.size != amplitudeRaw.size || patternRaw.isEmpty()) {
                            result.error("INVALID_ARGUMENTS", "Pattern and amplitude arrays must have the same non-zero length", null)
                            return@setMethodCallHandler
                        }
                        try {
                            val pattern = patternRaw.map { (it as Number).toLong() }.toLongArray()
                            val amplitude = amplitudeRaw.map { (it as Number).toInt() }.toIntArray()
                            vibrate(pattern, amplitude)
                            result.success(null)
                        } catch (e: Exception) {
                            result.error("VIBRATE_FAILED", e.message, null)
                        }
                    } else {
                        val duration = call.argument<Number>("duration")?.toLong() ?: 50L
                        vibrate(duration)
                        result.success(null)
                    }
                }
                else -> {
                    result.notImplemented()
                }
            }
        }
    }

    private fun startControlDispatch(events: EventChannel.EventSink) {
        // One discovery burst can include 32 blocks with an info packet and up to
        // seven name packets each, plus the endpoint's own notifications.
        val inbox = Channel<IncomingControlFrame>(capacity = 288)
        controlBridge = inbox
        controlDispatchJob = coroutineScope.launch(Dispatchers.Main) {
            for (frame in inbox) {
                if (hostMidiBackend?.portId?.let(activeSessions::get)?.generation != frame.generation) continue
                val record = mutableMapOf<String, Any>(
                    "generation" to frame.generation,
                    "sequence" to frame.sequence,
                    "timestampNs" to frame.timestampNs,
                )
                when (frame) {
                    is IncomingSysEx7 -> {
                        record["type"] = "sysex7"
                        record["group"] = frame.group
                        record["payload"] = frame.payload
                    }
                    is IncomingUmpStream -> {
                        record["type"] = "umpStream"
                        record["words"] = frame.words
                    }
                }
                events.success(record)
            }
        }
    }

    private fun stopControlDispatch() {
        val inbox = controlBridge
        controlBridge = null
        inbox?.cancel()
        controlDispatchJob?.cancel()
        controlDispatchJob = null
    }

    private fun isValidMcuBatch(events: LongArray, isUmp: Boolean): Boolean {
        if (events.isEmpty() || events.size % 2 != 0) return false
        for (i in events.indices step 2) {
            val word = events[i]
            val status = (word ushr 16) and 0xF0
            if (word ushr 28 != 2L || (word and 0x8080L) != 0L ||
                (!isUmp && (word and 0x0F000000L) != 0L) ||
                (status != 0x80L && status != 0x90L && status != 0xB0L && status != 0xE0L)
            ) return false
        }
        return true
    }

    private fun sendMcuBatch(host: NativeAndroidMidiBackend, events: LongArray) {
        for (i in events.indices step 2) {
            val word = events[i].toInt()
            val bytes = if (host.isUmp) {
                MidiChannelVoiceEncoding.writeWord(word, umpMsgBuffer)
                umpMsgBuffer
            } else {
                legacyMsgBuffer[0] = (word ushr 16).toByte()
                legacyMsgBuffer[1] = (word ushr 8).toByte()
                legacyMsgBuffer[2] = word.toByte()
                legacyMsgBuffer
            }
            // Remote-surface edges and relative ticks retain order and bypass generic echo history.
            host.send(bytes, 0, bytes.size, System.nanoTime())
        }
    }

    private fun isValidMidi2Batch(events: LongArray): Boolean {
        if (events.size < 4 || events[0] != -2L || (events.size - 1) % 3 != 0) return false
        for (i in 1 until events.size step 3) {
            if (events[i] !in 0L..0xFFFFFFFFL || events[i + 1] !in 0L..0xFFFFFFFFL ||
                events[i + 2] !in 0L..3L
            ) return false
            val word0 = events[i].toInt()
            when (word0 ushr 28) {
                2 -> {
                    val status = (word0 ushr 16) and 0xF0
                    if (events[i + 1] != 0L || (word0 and 0x8080) != 0 ||
                        (status != 0x80 && status != 0x90 && status != 0xB0 && status != 0xE0)
                    ) return false
                }
                4 -> if (!MidiChannelVoiceEncoding.supportsMidi2Controller(word0)) return false
                else -> return false
            }
        }
        return true
    }

    private inline fun withUsbCcBatch(dispatch: (UsbMidiCcBatch?) -> Unit) {
        val batch = hostMidiBackend?.usbCcBatch
        try {
            dispatch(batch)
        } finally {
            batch?.flush()
        }
    }

    private fun processMidi2Controller(
        word0: Int, word1: Int, isFinal: Boolean, nowNs: Long, acceptFeedback: Boolean,
        usbCcBatch: UsbMidiCcBatch?,
    ) {
        val host = hostMidiBackend
        val nativeMidi2 = host?.supportsMidi2 == true
        if (host != null && nativeMidi2) {
            MidiChannelVoiceEncoding.writeWord(word0, midi2MsgBuffer)
            MidiChannelVoiceEncoding.writeWord(word1, midi2MsgBuffer, 4)
            host.send(midi2MsgBuffer, 0, midi2MsgBuffer.size, nowNs)
        }

        processMidiEvent(
            MidiChannelVoiceEncoding.toMidi1Controller(word0, word1),
            isFinal, nowNs, acceptFeedback, sendToHost = !nativeMidi2, usbCcBatch = usbCcBatch
        )
    }

    private fun processMidiEvent(
        umpInt: Int,
        isFinal: Boolean,
        nowNs: Long,
        acceptFeedback: Boolean = false,
        sendToHost: Boolean = true,
        usbCcBatch: UsbMidiCcBatch? = null,
    ) {
        val status = (umpInt ushr 16) and 0xFF
        val data1 = (umpInt ushr 8) and 0xFF
        val data2 = umpInt and 0xFF

        if (sendHistory.shouldSend(status, data1, data2, isFinal, nowNs, acceptFeedback)) {
            sendToBackends(umpInt, status, data1, data2, nowNs, sendToHost, isFinal, usbCcBatch)
        }
    }

    private fun sendToBackends(
        umpInt: Int,
        status: Int,
        data1: Int,
        data2: Int,
        timestamp: Long,
        sendToHost: Boolean,
        isFinal: Boolean,
        usbCcBatch: UsbMidiCcBatch?,
    ) {
        legacyMsgBuffer[0] = status.toByte()
        legacyMsgBuffer[1] = data1.toByte()
        legacyMsgBuffer[2] = data2.toByte()

        MidiChannelVoiceEncoding.writeWord(umpInt, umpMsgBuffer)

        val host = hostMidiBackend
        if (sendToHost && host != null) {
            val bytes = if (host.isUmp) umpMsgBuffer else legacyMsgBuffer
            if (usbCcBatch != null) {
                usbCcBatch.send(bytes, timestamp, bufferCc = !isFinal && (status and 0xF0) == 0xB0)
            } else {
                host.send(bytes, 0, bytes.size, timestamp)
            }
        }

        // Selective Dispatch: Avoid internal routing loops in Peripheral Mode
        if (currentUsbMode != "peripheral") {
            // Send to virtual DAW out (e.g. FL Studio Mobile) only when in Host mode
            VirtualMidiService.activeInstance?.sendToDaw(legacyMsgBuffer, 0, legacyMsgBuffer.size)
        }
        
        // Send to Host PC/Mac via USB over UMP transport
        // Use real monotonic timestamp at point of transmission for accurate
        // event timing on the Windows host (some DAWs use packet timestamps).
        val peripheral = PeripheralMidiService.activeInstance
        if (peripheral != null) {
            peripheral.sendToHost(umpMsgBuffer, 0, umpMsgBuffer.size, System.nanoTime())
        } else {
            // Only log if we expect to be connected to help debug host-reconnect issues
            if (MidiSystemManager.usbHostConnected.value) {
                Log.w("MainActivity", "Attempted to send to host but PeripheralMidiService is null")
            }
        }
    }

    private fun getMidiDevices(): List<Map<String, Any>> {
        cachedDevicesList?.let { return it }

        val devicesList = mutableListOf<Map<String, Any>>()
        val devices = getAvailableMidiDevices()

        devices.forEach { (deviceInfo) ->
            val id = deviceInfo.id.toString()
            val properties = deviceInfo.properties
            val name = properties.getString(MidiDeviceInfo.PROPERTY_NAME) ?: "Unknown MIDI Device"
            val manufacturer = properties.getString(MidiDeviceInfo.PROPERTY_MANUFACTURER) ?: "Unknown Manufacturer"

            // Send all devices to Flutter; Dart will decide whether to hide our internal ports.

            val inputPorts = mutableListOf<Map<String, Any>>()
            val outputPorts = mutableListOf<Map<String, Any>>()

            deviceInfo.ports.forEach { portInfo ->
                var portName = portInfo.name
                if (portName.isNullOrEmpty()) {
                    // Try to provide intelligent fallbacks based on device name
                    if (name.contains("Minilab 3", ignoreCase = true) || name.contains("MiniLab3", ignoreCase = true)) {
                        portName = when (portInfo.portNumber) {
                            0 -> "MiniLab 3 MIDI"
                            1 -> "MiniLab 3 DIN Thru"
                            2 -> "MiniLab 3 MCU"
                            3 -> "MiniLab 3 ALV"
                            else -> "Port ${portInfo.portNumber}"
                        }
                    } else {
                        portName = "Port ${portInfo.portNumber}"
                    }
                }

                val portData = mapOf(
                    "number" to portInfo.portNumber,
                    "name" to portName
                )
                if (portInfo.type == android.media.midi.MidiDeviceInfo.PortInfo.TYPE_INPUT) {
                    inputPorts.add(portData)
                } else if (portInfo.type == android.media.midi.MidiDeviceInfo.PortInfo.TYPE_OUTPUT) {
                    outputPorts.add(portData)
                }
            }

            devicesList.add(
                mapOf(
                    "id" to id,
                    "name" to name,
                    "manufacturer" to manufacturer,
                    "inputPorts" to inputPorts,
                    "outputPorts" to outputPorts
                )
            )
        }

        cachedDevicesList = devicesList
        return devicesList
    }

    private fun vibrate(duration: Long) {
        val vibrator = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            val vibratorManager = getSystemService(Context.VIBRATOR_MANAGER_SERVICE) as VibratorManager
            vibratorManager.defaultVibrator
        } else {
            @Suppress("DEPRECATION")
            getSystemService(Context.VIBRATOR_SERVICE) as Vibrator
        }

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            vibrator.vibrate(VibrationEffect.createOneShot(duration, VibrationEffect.DEFAULT_AMPLITUDE))
        } else {
            @Suppress("DEPRECATION")
            vibrator.vibrate(duration)
        }
    }

    private fun vibrate(pattern: LongArray, amplitudes: IntArray) {
        val vibrator = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            val vibratorManager = getSystemService(Context.VIBRATOR_MANAGER_SERVICE) as VibratorManager
            vibratorManager.defaultVibrator
        } else {
            @Suppress("DEPRECATION")
            getSystemService(Context.VIBRATOR_SERVICE) as Vibrator
        }

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            vibrator.vibrate(VibrationEffect.createWaveform(pattern, amplitudes, -1))
        } else {
            @Suppress("DEPRECATION")
            vibrator.vibrate(pattern, -1)
        }
    }

    private fun connectToDevice(id: String, inputPortNumber: Int?, outputPortNumber: Int?, result: MethodChannel.Result) {
        val devices = getAvailableMidiDevices()
        val selectedDevice = devices.find { it.info.id.toString() == id }

        if (selectedDevice == null) {
            result.error("DEVICE_NOT_FOUND", "Could not find device with ID: $id", null)
            return
        }

        midiManager?.openDevice(selectedDevice.info, { device ->
            if (isDestroyed || isFinishing) {
                device?.close()
                return@openDevice
            }
            if (device != null) {
                // Tear down any previous connection before replacing hostMidiBackend.
                disconnectDevice()

                var inputPort: MidiInputPort? = null
                var outputPort: MidiOutputPort? = null

                // Open output port (receives from device into Android)
                val outPortToOpen = outputPortNumber ?: if (device.info.outputPortCount > 0) 0 else -1
                if (outPortToOpen >= 0 && outPortToOpen < device.info.outputPortCount) {
                    outputPort = device.openOutputPort(outPortToOpen)
                }

                // Open input port (sends from Android to device)
                val inPortToOpen = inputPortNumber ?: if (device.info.inputPortCount > 0) 0 else -1
                if (inPortToOpen >= 0 && inPortToOpen < device.info.inputPortCount) {
                    inputPort = device.openInputPort(inPortToOpen)
                }

                hostMidiBackend = NativeAndroidMidiBackend(
                    device, inputPort, outputPort, selectedDevice.isUmp,
                    isUsbPeripheral = isUsbPeripheral(selectedDevice.info),
                )
                setupMidiReceiver(selectedDevice.isUmp)

                result.success(true)
            } else {
                result.error("CONNECTION_FAILED", "Failed to open device", null)
            }
        }, mainThreadHandler)
    }

    private fun disconnectDevice() {
        val backendId = hostMidiBackend?.portId
        backendId?.let { id ->
            activeSessions[id]?.job?.cancel()
            activeSessions.remove(id)
        }
        hostMidiBackend?.close()
        hostMidiBackend = null
    }

    /**
     * Handles fatal hardware or stream failures reported by backends or services.
     */
    private fun handlePortFailure(portId: String) {
        android.util.Log.e("MainActivity", "Handling fatal port failure: $portId")
        
        if (portId == "peripheral_host") {
            // Special handling for USB Peripheral (OTG) disconnects
            MidiSystemManager.setUsbHostConnected(false)
            sendSystemEvent("usb_state", EVENT_USB_DISCONNECTED)
        } else if (portId == "virtual_daw") {
            // Cleanup virtual session if needed
            activeSessions[portId]?.job?.cancel()
            activeSessions.remove(portId)
            sendSystemEvent("DISCONNECT", mapOf("portId" to portId))
        } else {
            // For hardware devices, if the failing port is our active one, tear it down.
            if (hostMidiBackend?.portId == portId) {
                mainThreadHandler.post {
                    disconnectDevice()
                    sendSystemEvent("DISCONNECT", mapOf("portId" to portId))
                }
            }
        }
    }

    private fun setupMidiReceiver(isUmp: Boolean) {
        val backend = hostMidiBackend ?: return
        val backendId = backend.portId

        // Ensure no orphaned session coroutine remains for this backendId.
        activeSessions.remove(backendId)?.job?.cancel()

        val notifier = Channel<Unit>(capacity = Channel.CONFLATED)
        val portBuffer = MidiParser.IncomingEventsBuffer(1000, notifier)
        val generation = nextPortGeneration.incrementAndGet()

        val portJob = coroutineScope.launch {
            for (notification in notifier) {
                while (!portBuffer.isEmpty()) {
                    val batch = emptyBuffers.receive()
                    portBuffer.drainToBatch(batch, generation)
                    eventMultiplexer.send(batch)

                    // Batching yield: maintains UI smoothness (~120Hz) and prevents CPU spinning
                    delay(8)
                }
            }
        }

        activeSessions[backendId] = ActivePortSession(generation, portBuffer, portJob)

        var sequence = 0L
        val forwardSysEx = SysEx7Receiver { group, payload, timestamp ->
            val inbox = controlBridge
            if (inbox != null) {
                inbox.trySend(IncomingSysEx7(generation, ++sequence, group, timestamp, payload))
            }
        }
        val umpDecoder = if (isUmp) {
            UmpStreamDecoder(forwardSysEx, UmpStreamReceiver { word0, word1, word2, word3, timestamp ->
                controlBridge?.trySend(
                    IncomingUmpStream(generation, ++sequence, timestamp, intArrayOf(word0, word1, word2, word3))
                )
            })
        } else null
        val byteDecoder = if (isUmp) null else Midi1StreamDecoder(forwardSysEx)
        val huiReplyPending = AtomicBoolean(false)
        val forwardVoice: (Int, Int, Long) -> Unit = voice@{ word0, word1, timestamp ->
            val selection = huiSelection
            if (selection != null && selection.matches(generation) && backend.inputPort != null &&
                activeSessions[backendId]?.generation == generation
            ) {
                val reply = HuiHeartbeat.replyFor(word0, word1, isUmp)
                if (reply != null) {
                    if (huiReplyPending.compareAndSet(false, true)) {
                        val arrivalNs = System.nanoTime()
                        coroutineScope.launch(Dispatchers.IO) {
                            try {
                                val nowNs = System.nanoTime()
                                if (huiSelection === selection &&
                                    activeSessions[backendId]?.generation == generation &&
                                    HuiHeartbeat.canReply(arrivalNs, nowNs)
                                ) {
                                    backend.trySend(reply, 0, reply.size, nowNs)
                                }
                            } finally {
                                huiReplyPending.set(false)
                            }
                        }
                    }
                    if (selection.generation == null) return@voice
                }
            }
            MidiParser.processChannelVoice(
                word0, word1, timestamp, false, portBuffer, suppressionWindowNs, lastSentTime
            )
        }
        backend.startReceiving { msg, offset, count, timestamp ->
            val nowNs = if (timestamp == 0L) System.nanoTime() else timestamp
            if (umpDecoder != null) {
                umpDecoder.read(msg, offset, count, nowNs, forwardVoice)
            } else {
                byteDecoder?.read(msg, offset, count, nowNs, forwardVoice)
            }
        }
    }

    private fun getOrCreateVirtualSession(isVirtual: Boolean): MidiParser.IncomingEventsBuffer {
        val sessionId = if (isVirtual) "virtual_daw" else "peripheral_host"

        val session = activeSessions.computeIfAbsent(sessionId) {
            val notifier = Channel<Unit>(capacity = Channel.CONFLATED)
            val portBuffer = MidiParser.IncomingEventsBuffer(1000, notifier)
            val generation = nextPortGeneration.incrementAndGet()

            val portJob = coroutineScope.launch {
                for (notification in notifier) {
                    while (!portBuffer.isEmpty()) {
                        val batch = emptyBuffers.receive()
                        portBuffer.drainToBatch(batch, generation)
                        eventMultiplexer.send(batch)

                        delay(8)
                    }
                }
            }
            ActivePortSession(generation, portBuffer, portJob)
        }
        return session.buffer
    }

    fun handleIncomingVirtualMidi(msg: ByteArray, offset: Int, count: Int, timestamp: Long? = null) {
        if (count == 0) return
        val nowNs = timestamp ?: System.nanoTime()
        val buffer = getOrCreateVirtualSession(true)
        MidiParser.processMidiPayload(msg, offset, count, nowNs, true, buffer, suppressionWindowNs, lastSentTime, BuildConfig.DEBUG)
    }

    /**
     * Entry point for MIDI messages from the USB Peripheral service (acting as a controller).
     * Now called via the persistent MidiSystemManager flow.
     */
    internal fun handleIncomingPeripheralMidi(msg: ByteArray, offset: Int, count: Int, timestamp: Long? = null) {
        if (count == 0) return
        val nowNs = timestamp ?: System.nanoTime()
        val buffer = getOrCreateVirtualSession(false)
        MidiParser.processMidiPayload(msg, offset, count, nowNs, true, buffer, suppressionWindowNs, lastSentTime, BuildConfig.DEBUG)
    }

    /**
     * Specialized entry point for packed UMP values from MidiSystemManager,
     * avoiding intermediate ByteArray allocations.
     */
    private fun handleIncomingPeripheralUmp(ump: Int, timestamp: Long) {
        val buffer = getOrCreateVirtualSession(false)
        MidiParser.processSingleUmp(ump, timestamp, true, buffer, suppressionWindowNs, lastSentTime)
    }

    private fun setupMidiDeviceCallback() {
        if (deviceCallbacks.isEmpty()) {
            val callback = object : MidiManager.DeviceCallback() {
                override fun onDeviceAdded(device: MidiDeviceInfo) {
                    val id = device.id.toString()
                    if (shouldSuppressDuplicateDeviceEvent("added", id)) {
                        return
                    }

                    cachedDevicesList = null // Invalidate cache

                    val event = mapOf(
                        "type" to "added",
                        "id" to id
                    )
                    mainThreadHandler.post {
                        systemEventSink?.success(event)
                    }
                }

                override fun onDeviceRemoved(device: MidiDeviceInfo) {
                    val id = device.id.toString()
                    if (shouldSuppressDuplicateDeviceEvent("removed", id)) {
                        return
                    }

                    cachedDevicesList = null // Invalidate cache

                    // Disconnect if the removed device ID matches the current host backend portId.
                    if (hostMidiBackend?.portId == id) {
                        mainThreadHandler.post {
                            disconnectDevice()
                            // Instantly signal disconnect to Flutter to prevent ghost states
                            sendSystemEvent("DISCONNECT", mapOf("portId" to id))
                        }
                    } else {
                        val event = mapOf(
                            "type" to "removed",
                            "id" to id
                        )
                        mainThreadHandler.post {
                            systemEventSink?.success(event)
                        }
                    }
                }
            }
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                midiManager?.registerDeviceCallback(MidiManager.TRANSPORT_UNIVERSAL_MIDI_PACKETS, ContextCompat.getMainExecutor(this), callback)
                deviceCallbacks.add(callback)

                // Create a distinct instance for the second transport to ensure unregister succeeds for both
                val callback2 = object : MidiManager.DeviceCallback() {
                    override fun onDeviceAdded(device: MidiDeviceInfo) { callback.onDeviceAdded(device) }
                    override fun onDeviceRemoved(device: MidiDeviceInfo) { callback.onDeviceRemoved(device) }
                }
                midiManager?.registerDeviceCallback(MidiManager.TRANSPORT_MIDI_BYTE_STREAM, ContextCompat.getMainExecutor(this), callback2)
                deviceCallbacks.add(callback2)
            } else {
                @Suppress("DEPRECATION")
                midiManager?.registerDeviceCallback(callback, mainThreadHandler)
                deviceCallbacks.add(callback)
            }
        }
    }

    private fun teardownMidiDeviceCallback() {
        deviceCallbacks.forEach { callback ->
            midiManager?.unregisterDeviceCallback(callback)
        }
        deviceCallbacks.clear()
    }

    private fun sendSystemEvent(type: String, data: Map<String, Any>) {
        val event = data.toMutableMap()
        event["type"] = type
        mainThreadHandler.post {
            systemEventSink?.success(event)
        }
    }

    private fun startBatchDispatchTimer() {
        stopBatchDispatchTimer()
        batchDispatchJob = coroutineScope.launch(block = batchDispatchRunnable)
    }

    private fun stopBatchDispatchTimer() {
        batchDispatchJob?.cancel()
        batchDispatchJob = null
    }

    override fun onResume() {
        super.onResume()
        // Signal readiness to services that may have been throttled during pause
        activeInstance = this
    }

    override fun onPause() {
        // We do NOT teardown MIDI here to ensure persistent background connectivity,
        // but we invalidate the instance to prevent UI-bound callbacks from firing.
        // The core MIDI transport (Isolates/Coroutines) remains active.
        super.onPause()
    }

    override fun onTrimMemory(level: Int) {
        super.onTrimMemory(level)
    }

    override fun onDestroy() {
        mainThreadHandler.removeCallbacksAndMessages(null)
        huiSelection = null
        eventSink = null
        stopControlDispatch()
        systemEventSink = null
        coroutineScope.cancel()
        teardownMidiDeviceCallback()
        try {
            unregisterReceiver(usbStateReceiver)
        } catch (e: Exception) { }
        disconnectDevice()
        VirtualMidiService.activeInstance?.onDestroy()
        PeripheralMidiService.activeInstance?.onDestroy()
        MidiSystemManager.teardown()
        activeInstance = null
        super.onDestroy()
    }


}
