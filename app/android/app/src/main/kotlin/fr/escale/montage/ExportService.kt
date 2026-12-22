package fr.escale.montage

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder

/**
 * Service de premier plan pendant l'encodage : l'appli peut passer en arrière-plan (ou l'écran
 * s'éteindre) sans que le système n'arrête l'export. La notification montre l'avancement.
 * Le travail lui-même reste dans Renderer (même processus).
 */
class ExportService : Service() {
    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val type = if (Build.VERSION.SDK_INT >= 35) {
            ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROCESSING
        } else {
            ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC
        }
        startForeground(ID, notification(this, intent?.getIntExtra(EXTRA_PERCENT, -1) ?: -1), type)
        return START_NOT_STICKY
    }

    companion object {
        private const val CHANNEL = "export"
        private const val ID = 7
        private const val EXTRA_PERCENT = "percent"
        private var lastPercent = -2

        private fun notification(ctx: Context, percent: Int): Notification {
            val nm = ctx.getSystemService(NotificationManager::class.java)
            if (nm.getNotificationChannel(CHANNEL) == null) {
                nm.createNotificationChannel(
                    NotificationChannel(CHANNEL, ctx.getString(R.string.export_channel), NotificationManager.IMPORTANCE_LOW),
                )
            }
            val open = PendingIntent.getActivity(
                ctx, 0,
                Intent(ctx, MainActivity::class.java).addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP),
                PendingIntent.FLAG_IMMUTABLE,
            )
            return Notification.Builder(ctx, CHANNEL)
                .setSmallIcon(android.R.drawable.stat_sys_upload)
                .setContentTitle(ctx.getString(R.string.export_title))
                .setContentText(if (percent >= 0) "$percent %" else ctx.getString(R.string.export_text))
                .setProgress(100, maxOf(0, percent), percent < 0)
                .setOngoing(true)
                .setOnlyAlertOnce(true)
                .setContentIntent(open)
                .build()
        }

        fun start(ctx: Context) {
            lastPercent = -2
            ctx.startForegroundService(Intent(ctx, ExportService::class.java))
        }

        /** Avancement 0..1 dans la notification (au plus une mise à jour par pour cent). */
        fun progress(ctx: Context, p: Double) {
            val pc = (p * 100).toInt().coerceIn(0, 100)
            if (pc == lastPercent) return
            lastPercent = pc
            ctx.getSystemService(NotificationManager::class.java).notify(ID, notification(ctx, pc))
        }

        fun stop(ctx: Context) {
            ctx.stopService(Intent(ctx, ExportService::class.java))
        }
    }
}
