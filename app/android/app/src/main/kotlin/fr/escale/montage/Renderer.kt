package fr.escale.montage

import android.content.Context
import android.net.Uri
import android.os.Handler
import android.os.Looper
import androidx.media3.common.Effect
import androidx.media3.common.MediaItem
import androidx.media3.common.C
import androidx.media3.common.MimeTypes
import androidx.media3.common.audio.SpeedProvider
import androidx.media3.common.util.UnstableApi
import androidx.media3.effect.EscaleFrameRepeatEffect
import androidx.media3.effect.FrameDropEffect
import androidx.media3.effect.OverlayEffect
import androidx.media3.effect.Presentation
import androidx.media3.effect.TextureOverlay
import androidx.media3.transformer.Composition
import androidx.media3.transformer.DefaultEncoderFactory
import androidx.media3.transformer.EditedMediaItem
import androidx.media3.transformer.EditedMediaItemSequence
import androidx.media3.transformer.Effects
import androidx.media3.transformer.ExportException
import androidx.media3.transformer.ExportResult
import androidx.media3.transformer.ProgressHolder
import androidx.media3.transformer.Transformer
import androidx.media3.transformer.VideoEncoderSettings
import com.google.common.collect.ImmutableList
import java.io.File
import kotlin.math.abs
import kotlin.math.roundToLong

/**
 * Rendu de la timeline avec Media3 Transformer (encodeurs matériels, aucun composant GPL).
 *  - séquence vidéo : photos préparées (déjà au format), extraits vidéo (ralenti, fond flou)
 *  - séquence audio : la musique, avec fondu de fin
 *  - effets globaux (temps absolu) : titre, HUD GoPro, calques de la carte, fondu au noir
 * Les durées viennent des bornes globales en images : aucune dérive par rapport aux temps.
 */
@UnstableApi
class Renderer(private val ctx: Context) {
    private val main = Handler(Looper.getMainLooper())

    fun render(
        args: Map<*, *>,
        onProgress: (Double) -> Unit,
        onDone: (String) -> Unit,
        onError: (Throwable) -> Unit,
    ) {
        val w = (args["width"] as Number).toInt()
        val h = (args["height"] as Number).toInt()
        val fps = (args["fps"] as Number).toInt()
        val out = args["output"] as String
        val totalFrames = (args["totalFrames"] as Number).toInt()
        val totalUs = frameUs(totalFrames, fps)

        val items = ArrayList<EditedMediaItem>()
        val ducks = ArrayList<LongArray>()                         // plans au son d'origine (µs)
        var frame = 0
        for (s in args["shots"] as List<*>) {
            s as Map<*, *>
            val n = (s["frames"] as Number).toInt()
            val startUs = frameUs(frame, fps)
            val endUs = frameUs(frame + n, fps)
            val sound = s["sound"] == true
            if (sound) ducks += longArrayOf(startUs, endUs)
            items += item(s, w, h, fps, startUs, endUs, sound)
            frame += n
        }
        val withSound = ducks.isNotEmpty()

        // fondus enchaînés : fin prolongée du plan précédent, sous le plan suivant qui apparaît
        val tails = (args["tails"] as? List<*>).orEmpty().map { it as Map<*, *> }
        val windows = ArrayList<LongArray>()
        var tailSeq: EditedMediaItemSequence? = null
        if (tails.isNotEmpty()) {
            val b = EditedMediaItemSequence.Builder(setOf(C.TRACK_TYPE_VIDEO))
            var cursor = 0L
            for (t in tails) {
                val at = (t["at"] as Number).toInt()
                val n = (t["frames"] as Number).toInt()
                val a = frameUs(at, fps)
                val e = frameUs(at + n, fps)
                if (a > cursor) b.addGap(a - cursor)
                b.addItem(item(t, w, h, fps, a, e, false))
                windows += longArrayOf(a, e)
                cursor = e
            }
            if (totalUs > cursor) b.addGap(totalUs - cursor)
            tailSeq = b.build()
        }

        // départ choisi dans la timeline ; le fondu de sortie compte depuis ce départ
        val musicStartUs = ((args["musicStart"] as? Number)?.toDouble() ?: 0.0).let { (it * 1e6).toLong() }
        val music = MediaItem.Builder()
            .setUri(Uri.parse(args["music"] as String))
            .setClippingConfiguration(
                MediaItem.ClippingConfiguration.Builder()
                    .setStartPositionUs(musicStartUs)
                    .setEndPositionUs(musicStartUs + totalUs)
                    .build(),
            )
            .build()
        val fadeAudio = (args["fadeAudio"] as Number).toDouble()
        val duck = (args["duck"] as? Number)?.toDouble() ?: 0.3
        val musicItem = EditedMediaItem.Builder(music)
            .setRemoveVideo(true)
            .setEffects(Effects(listOf(MusicGain(totalUs, fadeAudio, ducks, duck)), listOf()))
            .build()

        val overlays = ImmutableList.builder<TextureOverlay>()
        for (o in (args["overlays"] as? List<*>).orEmpty()) {             // titre, textes des plans
            o as Map<*, *>
            overlays.add(
                TextOverlay(
                    o["path"] as String, (o["start"] as Number).toInt(), (o["frames"] as Number).toInt(),
                    (o["fade"] as Number).toInt(), fps,
                ),
            )
        }
        val hud = (args["hud"] as? List<*>).orEmpty().map { e ->
            e as Map<*, *>
            (e["start"] as Number).toInt() to (e["values"] as List<*>).map { it as String }
        }
        if (hud.isNotEmpty()) overlays.add(HudOverlay(hud, w, h, fps))
        (args["map"] as? Map<*, *>)?.let {
            overlays.add(FramesOverlay(it["dir"] as String, (it["start"] as Number).toInt(), (it["count"] as Number).toInt(), fps))
        }
        val globalFx = listOf<Effect>(
            Presentation.createForWidthAndHeight(w, h, Presentation.LAYOUT_SCALE_TO_FIT),
            OverlayEffect(overlays.build()),
            FadeToBlack(totalUs, (args["fadeVideo"] as Number).toDouble()),
        )

        // séquence principale en premier : elle est dessinée au-dessus et donne le rythme des images
        val mainSeq = if (withSound) {
            EditedMediaItemSequence.Builder(setOf(C.TRACK_TYPE_AUDIO, C.TRACK_TYPE_VIDEO)).addItems(items).build()
        } else {
            EditedMediaItemSequence.withVideoFrom(items)
        }
        val sequences = listOfNotNull(mainSeq, tailSeq, EditedMediaItemSequence.withAudioFrom(listOf(musicItem)))
        val cb = Composition.Builder(sequences)
            .setEffects(Effects(listOf(), globalFx))
            .setHdrMode(Composition.HDR_MODE_TONE_MAP_HDR_TO_SDR_USING_OPEN_GL)
        if (tailSeq != null) cb.setVideoCompositorSettings(CrossfadeSettings(w, h, windows))
        val composition = cb.build()

        // 16 Mbit/s en 1080p, proportionnel à la définition (4K : 50 Mbit/s)
        val bitrate = (16_000_000.0 * w * h / (1920.0 * 1080)).toInt().coerceIn(8_000_000, 50_000_000)
        val holder = ProgressHolder()
        var running = true
        lateinit var transformer: Transformer
        val poll = object : Runnable {
            override fun run() {
                if (!running) return
                if (transformer.getProgress(holder) == Transformer.PROGRESS_STATE_AVAILABLE) {
                    onProgress(holder.progress / 100.0)
                }
                main.postDelayed(this, 300)
            }
        }
        transformer = Transformer.Builder(ctx)
            .setVideoMimeType(MimeTypes.VIDEO_H264)
            .setAudioMimeType(MimeTypes.AUDIO_AAC)
            .setEncoderFactory(
                DefaultEncoderFactory.Builder(ctx)
                    .setRequestedVideoEncoderSettings(VideoEncoderSettings.Builder().setBitrate(bitrate).build())
                    .build(),
            )
            .addListener(object : Transformer.Listener {
                override fun onCompleted(composition: Composition, exportResult: ExportResult) {
                    running = false
                    onDone(out)
                }

                override fun onError(composition: Composition, exportResult: ExportResult, exportException: ExportException) {
                    running = false
                    onError(exportException)
                }
            })
            .build()
        File(out).delete()
        transformer.start(composition, out)
        main.post(poll)
    }

    /**
     * Élément de séquence : photo préparée (déjà au format) ou extrait vidéo (ralenti, cadence
     * ramenée à celle du film, fond flou), de [startUs] à [endUs] dans le film.
     */
    private fun item(s: Map<*, *>, w: Int, h: Int, fps: Int, startUs: Long, endUs: Long, sound: Boolean): EditedMediaItem {
        val outUs = endUs - startUs
        if (s["type"] == "image") {
            val mi = MediaItem.Builder()
                .setUri(Uri.fromFile(File(s["path"] as String)))
                .setImageDurationMs((endUs + 500) / 1000 - (startUs + 500) / 1000)   // bornes globales : pas de dérive
                .build()
            return EditedMediaItem.Builder(mi).setFrameRate(fps).build()
        }
        val start = (s["start"] as Number).toDouble()
        val speed = (s["speed"] as Number).toDouble()
        val srcFps = (s["fps"] as? Number)?.toDouble() ?: fps.toDouble()
        val srcUs = (outUs * speed).roundToLong()
        val st = (start * 1e6).roundToLong()
        val clip = MediaItem.ClippingConfiguration.Builder()
            .setStartPositionUs(st)
            .setEndPositionUs(st + srcUs)
            .build()
        val uri = s["uri"] as String
        val mi = MediaItem.Builder()
            .setUri(if (uri.startsWith("/")) Uri.fromFile(File(uri)) else Uri.parse(uri))
            .setClippingConfiguration(clip)
            .build()
        // cadence du film : après le ralenti (appliqué à la source), images en trop retirées,
        // ou images répétées si le clip est plus lent que le film
        val cadence: Effect = if (srcFps * speed < fps - 0.5) {
            EscaleFrameRepeatEffect(fps.toFloat())
        } else {
            FrameDropEffect.createDefaultFrameDropEffect(fps.toFloat())
        }
        val b = EditedMediaItem.Builder(mi)
            .setRemoveAudio(!sound)
            .setEffects(Effects(listOf(), listOf(cadence, BlurFillEffect(w, h))))
        if (abs(speed - 1.0) > 1e-6) b.setSpeed(ConstantSpeed(speed.toFloat()))  // ralenti
        return b.build()
    }

    /** Vitesse constante sur tout l'extrait. */
    private class ConstantSpeed(private val speed: Float) : SpeedProvider {
        override fun getSpeed(timeUs: Long): Float = speed
        override fun getNextSpeedChangeTimeUs(timeUs: Long): Long = C.TIME_UNSET
    }

    companion object {
        /** Instant (µs) de l'image f : bornes globales, sans dérive. */
        fun frameUs(f: Int, fps: Int): Long = (f * 1_000_000L + fps / 2) / fps
    }
}
