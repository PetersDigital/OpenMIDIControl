// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial
package com.petersdigital.openmidicontrol

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.IBinder

/** Gives the live, activity-owned Network MIDI session foreground priority while the screen locks. */
class NetworkMidi2ForegroundService : Service() {
    companion object {
        const val ACTION_START = "com.petersdigital.openmidicontrol.action.START_NETWORK_MIDI"
        const val ACTION_STOP = "com.petersdigital.openmidicontrol.action.STOP_NETWORK_MIDI"
        private const val CHANNEL_ID = "network_midi_session"
        private const val NOTIFICATION_ID = 1
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onCreate() {
        super.onCreate()
        // Enter foreground immediately on creation so rapid start->stop sequences
        // never trigger ForegroundServiceDidNotStartInTimeException on Android 12+.
        promoteForeground()
    }

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent?.action == ACTION_STOP) {
            stopForeground(STOP_FOREGROUND_REMOVE)
            stopSelf(startId)
            return START_NOT_STICKY
        }
        promoteForeground()
        return START_NOT_STICKY
    }

    private fun promoteForeground() {
        getSystemService(NotificationManager::class.java).createNotificationChannel(
            NotificationChannel(CHANNEL_ID, "Network MIDI", NotificationManager.IMPORTANCE_LOW),
        )
        val open = PendingIntent.getActivity(
            this, 0, Intent(this, MainActivity::class.java),
            PendingIntent.FLAG_IMMUTABLE,
        )
        val notification = Notification.Builder(this, CHANNEL_ID)
            .setSmallIcon(android.R.drawable.stat_notify_sync)
            .setContentTitle("Network MIDI connected")
            .setContentText("OpenMIDIControl is connected to a MIDI peer.")
            .setContentIntent(open)
            .setOngoing(true)
            .build()
        startForeground(NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_CONNECTED_DEVICE)
    }
}
