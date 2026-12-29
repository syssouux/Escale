package fr.escale.montage

import android.content.Context
import android.os.Build
import android.util.Log
import java.io.File
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

/**
 * Garde la trace d'un plantage (exception Kotlin non rattrapée, sur n'importe quel fil) pour
 * l'afficher au lancement suivant : sans câble ni adb, c'est le seul moyen d'en connaître la cause.
 */
object CrashLog {
    private const val FILE = "dernier-plantage.txt"
    @Volatile private var installed = false

    fun install(ctx: Context, version: String) {
        if (installed) return
        installed = true
        val file = File(ctx.filesDir, FILE)
        val previous = Thread.getDefaultUncaughtExceptionHandler()
        Thread.setDefaultUncaughtExceptionHandler { thread, e ->
            try {
                val date = SimpleDateFormat("yyyy-MM-dd HH:mm:ss", Locale.ROOT).format(Date())
                file.writeText(
                    "Escale Tempo $version — $date\n" +
                        "${Build.MANUFACTURER} ${Build.MODEL}, Android ${Build.VERSION.RELEASE}\n" +
                        "fil : ${thread.name}\n\n" + Log.getStackTraceString(e)
                )
            } catch (_: Throwable) {
                // mémoire épuisée ou disque plein : tant pis pour le rapport
            }
            previous?.uncaughtException(thread, e)
        }
    }

    /** Rapport du dernier plantage, effacé une fois lu ; null s'il n'y en a pas. */
    fun take(ctx: Context): String? {
        val file = File(ctx.filesDir, FILE)
        if (!file.exists()) return null
        val text = try {
            file.readText()
        } catch (_: Exception) {
            null
        }
        file.delete()
        return text
    }
}
